#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Adds lines to the log's file and replaces it when it is full. Every call blocks.
///
/// Each write opens the folder and the file again. So nothing written goes to a file that somebody
/// moved or deleted, a failure leaves no state to clean up, and an idle log holds nothing open.
struct AuditFile: Sendable {
    static let name = "audit.jsonl"

    /// Part of a failed write that couldn't be removed.
    private struct Leftover {
        let device: dev_t
        let file: ino_t
        let start: Int64
        let end: Int64
    }

    let folder: String
    let sizeLimit: Int
    let filesKept: Int
    let calls: any FileCalls
    private var leftover: Leftover?

    init(folder: String, sizeLimit: Int, filesKept: Int, calls: any FileCalls) {
        self.folder = folder
        self.sizeLimit = sizeLimit
        self.filesKept = filesKept
        self.calls = calls
    }

    /// Adds all of `lines`, which end in a line end, or throws and adds nothing.
    mutating func append(_ lines: [UInt8], forceToDisk: Bool) throws(AuditLogError) {
        let folder = try openFolder()
        let file = try openFile(in: folder, adding: lines.count)
        let before = try status(of: file)
        let size = Int64(before.st_size)
        // A crash may have cut the last line short. It stays as it is, on a line of its own.
        let bytes = try endsLine(file, size: size) ? lines : [0x0A] + lines
        do throws(AuditLogError) {
            var written = 0
            while written < bytes.count {
                let count = try step(.write) { () throws(SystemError) in try calls.write(bytes[written...], to: file.raw) }
                guard count > 0 else { throw .system(.write, code: EIO) }
                written += count
            }
            if forceToDisk {
                try step(.forceToDisk) { () throws(SystemError) in try calls.forceToDisk(file.raw, in: folder.raw) }
            }
        } catch {
            // The actions are refused, so no line may say otherwise.
            do {
                try calls.truncate(file.raw, to: size)
            } catch {
                if let end = try? status(of: file).st_size {
                    leftover = Leftover(device: before.st_dev, file: before.st_ino, start: size, end: Int64(end))
                }
            }
            throw error
        }
    }

    // MARK: Opening

    private func openFolder() throws(AuditLogError) -> Descriptor {
        let raw = open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard raw >= 0 else {
            // A link gives one or the other.
            let code = errno
            throw code == ELOOP || code == ENOTDIR ? .folderNotPrivate : .system(.openFolder, code: code)
        }
        let folder = Descriptor(raw: raw)
        let status = try status(of: folder)
        guard status.st_uid == geteuid(), status.st_mode & 0o022 == 0 else { throw .folderNotPrivate }
        return folder
    }

    /// Opens the file, replaced if `count` more bytes don't fit, and locked against other processes.
    private mutating func openFile(in folder: borrowing Descriptor, adding count: Int) throws(AuditLogError) -> Descriptor {
        // Again after replacing it, and if another process just did.
        for _ in 0..<4 {
            let raw = openat(folder.raw, Self.name, O_RDWR | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard raw >= 0 else {
                let code = errno
                throw code == ELOOP ? .fileNotPrivate : .system(.openFile, code: code)
            }
            let file = Descriptor(raw: raw)
            // Never waits, so a process that keeps the lock can't make this one hang.
            guard flock(file.raw, LOCK_EX | LOCK_NB) == 0 else {
                let code = errno
                throw code == EWOULDBLOCK ? .inUse : .system(.openFile, code: code)
            }
            let status = try status(of: file)
            guard status.st_mode & S_IFMT == S_IFREG, status.st_uid == geteuid(), status.st_mode & 0o077 == 0,
                  status.st_nlink <= 1
            else { throw .fileNotPrivate }
            guard let current = try self.status(of: Self.name, in: folder),
                  current.st_dev == status.st_dev, current.st_ino == status.st_ino
            else { continue }

            var size = Int64(status.st_size)
            if let old = leftover {
                if old.device == status.st_dev, old.file == status.st_ino, old.end == size {
                    try step(.repair) { () throws(SystemError) in try calls.truncate(file.raw, to: old.start) }
                    size = old.start
                }
                leftover = nil
            }
            // Below the limit, so that there is room to end a line cut short.
            if size == 0 || size + Int64(count) < Int64(sizeLimit) { return file }
            try replaceFile(in: folder)
        }
        throw .inUse
    }

    /// Gives every file the next number. If it stops halfway, the next call goes on from there.
    private func replaceFile(in folder: borrowing Descriptor) throws(AuditLogError) {
        func numbered(_ number: Int) -> String { number == 0 ? Self.name : "\(Self.name).\(number)" }
        // Left from a time when more files were kept.
        var extra = filesKept + 1
        while try status(of: numbered(extra), in: folder) != nil {
            guard unlinkat(folder.raw, numbered(extra), 0) == 0 else { throw .system(.replace, code: errno) }
            extra += 1
        }
        // Up to the first number that is free, or else over the oldest file.
        var last = 1
        while last < filesKept, try status(of: numbered(last), in: folder) != nil { last += 1 }
        for number in stride(from: last, to: 0, by: -1) {
            try step(.replace) { () throws(SystemError) in
                try calls.rename(numbered(number - 1), to: numbered(number), in: folder.raw)
            }
        }
    }

    // MARK: Looking

    private func status(of file: borrowing Descriptor) throws(AuditLogError) -> stat {
        var status = stat()
        guard fstat(file.raw, &status) == 0 else { throw .system(.inspect, code: errno) }
        return status
    }

    /// `nil` if there is no such file.
    private func status(of name: String, in folder: borrowing Descriptor) throws(AuditLogError) -> stat? {
        var status = stat()
        if fstatat(folder.raw, name, &status, AT_SYMLINK_NOFOLLOW) == 0 { return status }
        guard errno == ENOENT else { throw .system(.inspect, code: errno) }
        return nil
    }

    private func endsLine(_ file: borrowing Descriptor, size: Int64) throws(AuditLogError) -> Bool {
        guard size > 0 else { return true }
        var last: UInt8 = 0
        guard pread(file.raw, &last, 1, off_t(size - 1)) == 1 else { throw .system(.inspect, code: errno) }
        return last == 0x0A
    }

    private func step<T>(_ step: AuditLogError.Step, _ body: () throws(SystemError) -> T) throws(AuditLogError) -> T {
        do { return try body() } catch { throw .system(step, code: error.code) }
    }
}
