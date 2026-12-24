@testable import AuditLog
import Foundation
import HTTPCore
import MailCore
import Synchronization
import Testing

/// A private folder in `$TMPDIR`, deleted with its value.
final class TestFolder: Sendable {
    let path = FileManager.default.temporaryDirectory.path + "/audit-\(UUID().uuidString)"

    init() throws { try create() }
    deinit { try? FileManager.default.removeItem(atPath: path) }

    func create(mode: Int = 0o700) throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
        try setMode(mode, of: path)
    }

    func remove() throws { try FileManager.default.removeItem(atPath: path) }

    func setMode(_ mode: Int, of path: String) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
    }

    func path(_ name: String = AuditFile.name) -> String { "\(path)/\(name)" }
    var names: [String] { get throws { try FileManager.default.contentsOfDirectory(atPath: path).sorted() } }

    func text(_ name: String = AuditFile.name) throws -> String {
        String(decoding: try Data(contentsOf: URL(fileURLWithPath: path(name))), as: UTF8.self)
    }

    func write(_ text: String, to name: String = AuditFile.name, mode: Int = 0o600) throws {
        try Data(text.utf8).write(to: URL(fileURLWithPath: path(name)))
        try setMode(mode, of: path(name))
    }
}

/// Real calls on real files, except for the faults asked for.
final class FaultyCalls: FileCalls {
    struct Faults {
        /// Bytes that still fit on the disk.
        var room: Int?
        /// The most that one call writes.
        var longestWrite = Int.max
        var truncateFails = false
        var syncFails = false
        /// Renames that work before one fails.
        var renamesLeft: Int?
        var writes = 0
        var syncs = 0
    }

    private let state = Mutex(Faults())
    private let system = SystemFileCalls()

    var faults: Faults { state.withLock { $0 } }
    func set(_ change: (inout Faults) -> Void) { state.withLock { change(&$0) } }

    func write(_ bytes: ArraySlice<UInt8>, to file: Int32) throws(SystemError) -> Int {
        let count = state.withLock { state in
            state.writes += 1
            let count = min(bytes.count, state.longestWrite, state.room ?? .max)
            state.room? -= count
            return count
        }
        guard count > 0 else { throw SystemError(code: ENOSPC) }
        return try system.write(bytes.prefix(count), to: file)
    }

    func truncate(_ file: Int32, to size: Int64) throws(SystemError) {
        if faults.truncateFails { throw SystemError(code: EIO) }
        try system.truncate(file, to: size)
    }

    func rename(_ name: String, to newName: String, in folder: Int32) throws(SystemError) {
        let fails = state.withLock { state in
            if state.renamesLeft == 0 { return true }
            state.renamesLeft? -= 1
            return false
        }
        if fails { throw SystemError(code: EIO) }
        try system.rename(name, to: newName, in: folder)
    }

    func forceToDisk(_ file: Int32, in folder: Int32) throws(SystemError) {
        set { $0.syncs += 1 }
        if faults.syncFails { throw SystemError(code: EIO) }
    }
}

func address(_ text: String) throws -> EmailAddress {
    let list = ByteBuffer(bytes: text.utf8).withReadableSpan { AddressList(parsing: $0) }
    return try #require(list.mailboxes.first).address
}

func makeRecord(
    uid: UInt32 = 42, agent: String = "support", folder: String = "INBOX", action: AuditRecord.Action = .read,
    result: AuditRecord.Result = .allowed
) throws -> AuditRecord {
    AuditRecord(
        time: 1_798_072_080, agent: try .init(agent), account: try .init("work"), action: action,
        subject: .message(try .init(folder), uidValidity: 7, uid: uid), result: result)
}

/// The error thrown by `body`, or `nil`.
func failure(_ body: () throws(AuditLogError) -> Void) -> AuditLogError? {
    do throws(AuditLogError) {
        try body()
        return nil
    } catch {
        return error
    }
}

#if canImport(Darwin)
/// Gives the file or folder an access control list with one entry for everybody, or removes the list.
/// `chmod` would need another process.
func setAccessList(_ entry: String?, of path: String) throws {
    let text = "!#acl 1\n" + (entry.map { "group:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:\($0)\n" } ?? "")
    let list = try #require(acl_from_text(text))
    defer { acl_free(UnsafeMutableRawPointer(list)) }
    try #require(acl_set_file(path, ACL_TYPE_EXTENDED, list) == 0, "\(String(cString: strerror(errno)))")
}
#endif
