import HTTPCore

/// Why a record wasn't written. The action it belongs to must then be refused.
package enum AuditLogError: Error, Sendable, Hashable {
    package enum Step: Sendable, Hashable { case openFolder, openFile, inspect, replace, write, repair, forceToDisk }

    /// A name or a line is longer than `limit` bytes.
    case tooLong(limit: Int)
    /// Too many records are waiting, or the log has stopped.
    case notAccepted
    /// The folder must belong to this user, and nobody else may be able to write in it.
    case folderNotPrivate
    /// The file must be an ordinary one of this user, with mode 0600 and no second name.
    case fileNotPrivate
    /// Another process is writing to the log.
    case inUse
    case system(Step, code: Int32)
}

/// The record of what agents asked for and what was decided: `audit.jsonl`, one line of JSON each.
///
/// ``run()`` owns the files. Everybody else calls ``record(_:)`` and does the action only once that
/// has returned. It waits for the disk, so an HTTP handler must never call it.
///
/// When the file is full it becomes `audit.jsonl.1`, the one before it `audit.jsonl.2`, and so on.
/// The oldest is deleted.
package final class AuditLog: Sendable {
    package struct Settings: Sendable {
        /// The file is replaced before it gets longer than this, in bytes. Only a single longer record
        /// goes past it.
        package var fileSizeLimit = 10 * 1024 * 1024
        /// How many replaced files are kept.
        package var filesKept = 10
        /// How many records may wait.
        package var waitingLimit = 256

        package init() {}
    }

    private struct Entry: Sendable {
        let line: [UInt8]
        let mustReachDisk: Bool
        let continuation: CheckedContinuation<Result<Void, AuditLogError>, Never>
    }

    /// The most that is written at once, unless one record is longer.
    private static let batchLimit = 256 * 1024

    private let settings: Settings
    private let file: AuditFile
    private let entries: BoundedAsyncQueue<Entry>

    /// - Parameter folder: must exist, belong to this user and not be writable by others. It is checked
    ///   for each write and never created or changed.
    package convenience init(folder: String, settings: Settings = Settings()) {
        self.init(folder: folder, settings: settings, calls: SystemFileCalls())
    }

    init(folder: String, settings: Settings, calls: any FileCalls) {
        precondition(settings.fileSizeLimit > 0 && settings.filesKept > 0 && settings.waitingLimit > 0)
        self.settings = settings
        file = AuditFile(folder: folder, sizeLimit: settings.fileSizeLimit, filesKept: settings.filesKept, calls: calls)
        entries = BoundedAsyncQueue(capacity: settings.waitingLimit)
    }

    /// How many records wait for the next write.
    var waitingCount: Int { entries.bufferedCount }

    /// Returns once the record is written, and on the disk if it
    /// ``AuditRecord/mustReachDisk``. If it throws, refuse the action.
    ///
    /// Cancelling the task doesn't stop it. It waits until ``run()`` is called.
    package func record(_ record: AuditRecord) async throws(AuditLogError) {
        let line = try record.line()
        let result = await withCheckedContinuation { continuation in
            let entry = Entry(line: line, mustReachDisk: record.mustReachDisk, continuation: continuation)
            if !entries.trySend(entry) { continuation.resume(returning: .failure(.notAccepted)) }
        }
        try result.get()
    }

    /// Writes records until the task is cancelled, and then those still waiting. Call it once.
    ///
    /// Stop everything that records before stopping this.
    package func run() async {
        await withTaskCancellationHandler {
            await write()
        } onCancel: {
            entries.finish()
        }
    }

    private func write() async {
        var file = file
        var next = await entries.next()
        while let first = next {
            next = nil
            var batch = [first]
            var lines = first.line
            // What came in during the last write goes out together.
            while let entry = entries.tryNext() {
                guard lines.count + entry.line.count <= min(Self.batchLimit, settings.fileSizeLimit) else {
                    next = entry
                    break
                }
                batch.append(entry)
                lines += entry.line
            }
            let result: Result<Void, AuditLogError>
            (file, result) = await blocking { [file, lines, forceToDisk = batch.contains(where: \.mustReachDisk)] in
                var file = file
                do throws(AuditLogError) {
                    try file.append(lines, forceToDisk: forceToDisk)
                    return (file, .success(()))
                } catch {
                    return (file, .failure(error))
                }
            }
            for entry in batch { entry.continuation.resume(returning: result) }
            if next == nil { next = await entries.next() }
        }
    }
}
