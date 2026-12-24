import AuditLog
import Foundation
import HTTPCore
import MailCore
@testable import Outbox
import Policy
import Synchronization
import Testing

/// A private folder in `$TMPDIR`, deleted with its value.
final class TestFolder: Sendable {
    let path = FileManager.default.temporaryDirectory.path + "/ledger-\(UUID().uuidString)"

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

    func path(_ name: String = LedgerFile.name) -> String { "\(path)/\(name)" }
    var names: [String] { get throws { try FileManager.default.contentsOfDirectory(atPath: path).sorted() } }
    func bytes(_ name: String = LedgerFile.name) throws -> [UInt8] { [UInt8](try Data(contentsOf: URL(fileURLWithPath: path(name)))) }

    func write(_ bytes: [UInt8], to name: String = LedgerFile.name, mode: Int = 0o600) throws {
        try Data(bytes).write(to: URL(fileURLWithPath: path(name)))
        try setMode(mode, of: path(name))
    }
}

/// A clock whose real time, wall clock and starts of the machine a test controls.
final class TestClock: Sendable {
    struct State {
        /// Real time in milliseconds. Only a test can know it.
        var real: Int64 = 0
        var boot: UInt8 = 1
        /// Real time when the monotonic clock would have been 0. It needn't be the start of the machine.
        var origin: Int64 = -5_000_000
        /// How far the wall clock is off, in seconds.
        var wallError: Int64 = 0
    }

    private let state = Mutex(State())

    var real: Int64 { state.withLock { $0.real } }
    func advance(_ milliseconds: Int64) { state.withLock { $0.real += milliseconds } }
    func setWall(error: Int64) { state.withLock { $0.wallError = error } }

    /// The machine starts again, and its monotonic clock with it.
    func reboot(origin: Int64) {
        state.withLock { state in
            state.real += 1
            state.boot &+= 1
            state.origin = state.real - origin
        }
    }

    var clock: LedgerClock {
        LedgerClock { [self] in
            state.withLock { state in
                .init(boot: [state.boot], elapsed: state.real - state.origin,
                      wall: 1_798_000_000 + state.real / 1000 + state.wallError)
            }
        }
    }
}

/// Real calls on real files, except for the faults asked for. Knows what a power cut could take away.
final class TestDisk: LedgerFileCalls {
    enum Fault: Sendable, Hashable {
        /// An error, and nothing was done.
        case fail
        /// An error, although it was done.
        case failAfter
        /// The program ends. A write gets this many bytes done; any other call is done if it isn't 0.
        case crash(after: Int)
    }

    struct State {
        var callCount = 0
        /// The number of the call that goes wrong, counted from 1.
        var faultAt = 0
        var fault = Fault.fail
        /// Bytes that still fit on the disk.
        var room: Int?
        var longestWrite = Int.max
        var isDead = false
        /// Every call, for tests that go through all of them.
        var log: [(name: String, size: Int)] = []
        /// Sizes that are safe, by inode.
        var safeSizes: [ino_t: Int] = [:]
        /// Files that lost their name since the folder was last forced to disk.
        var replaced: [[UInt8]] = []
        var syncCount = 0
    }

    private let state = Mutex(State())
    private let system = SystemFileCalls()
    private let folder: TestFolder

    init(_ folder: TestFolder) { self.folder = folder }

    var callCount: Int { state.withLock { $0.callCount } }
    var syncCount: Int { state.withLock { $0.syncCount } }
    var log: [(name: String, size: Int)] { state.withLock { $0.log } }
    var isDead: Bool { state.withLock { $0.isDead } }
    func set(_ change: (inout State) -> Void) { state.withLock { change(&$0) } }

    /// `number` calls from now, one goes wrong.
    func plan(_ fault: Fault, inCalls number: Int) { set { ($0.fault, $0.faultAt) = (fault, $0.callCount + number) } }

    func reset() { set { ($0.faultAt, $0.room, $0.isDead, $0.longestWrite) = (0, nil, false, .max) } }

    /// The machine lost power: what wasn't forced to disk is there, partly there or gone.
    func losePower(using random: inout some RandomNumberGenerator) throws {
        let state = self.state.withLock { state in
            defer { state.replaced = [] }
            return state
        }
        if let old = state.replaced.randomElement(using: &random), Bool.random(using: &random) {
            try? FileManager.default.removeItem(atPath: folder.path())
            try folder.write(old)
        } else if let size = size(of: folder.path()) {
            let safe = min(size.bytes, state.safeSizes[size.inode] ?? 0)
            #expect(cutFile(folder.path(), off_t(Int.random(in: safe...size.bytes, using: &random))) == 0)
        }
    }

    private func size(of path: String) -> (bytes: Int, inode: ino_t)? {
        var status = stat()
        return lstat(path, &status) == 0 ? (Int(status.st_size), status.st_ino) : nil
    }

    private func size(of file: Int32) -> (bytes: Int, inode: ino_t) {
        var status = stat()
        #expect(fstat(file, &status) == 0)
        return (Int(status.st_size), status.st_ino)
    }

    private func call<T>(_ name: String, _ body: () throws(SystemError) -> T) throws(SystemError) -> T {
        let fault = try begin(name, 0)
        if fault == .fail || fault == .crash(after: 0) { throw SystemError(code: EIO) }
        let result = try body()
        if fault != nil { throw SystemError(code: EIO) }
        return result
    }

    private func begin(_ name: String, _ size: Int) throws(SystemError) -> Fault? {
        let (isDead, fault) = state.withLock { state -> (Bool, Fault?) in
            if state.isDead { return (true, nil) }
            state.callCount += 1
            state.log.append((name, size))
            guard state.callCount == state.faultAt else { return (false, nil) }
            if case .crash = state.fault { state.isDead = true }
            return (false, state.fault)
        }
        if isDead { throw SystemError(code: EIO) }
        return fault
    }

    func write(_ bytes: ArraySlice<UInt8>, to file: Int32) throws(SystemError) -> Int {
        let fault = try begin("write", bytes.count)
        let limit = state.withLock { state in
            let limit = min(bytes.count, state.longestWrite, state.room ?? .max)
            state.room? -= limit
            return limit
        }
        switch fault {
        case nil:
            guard limit > 0 else { throw SystemError(code: ENOSPC) }
            return try system.write(bytes.prefix(limit), to: file)
        case .fail: break
        case .failAfter: _ = try system.write(bytes.prefix(limit), to: file)
        case .crash(let count): _ = try system.write(bytes.prefix(min(count, limit)), to: file)
        }
        throw SystemError(code: EIO)
    }

    func truncate(_ file: Int32, to size: Int64) throws(SystemError) {
        Issue.record("the ledger never makes a file shorter")
    }

    func rename(_ name: String, to newName: String, in folder: Int32) throws(SystemError) {
        try call("rename") { () throws(SystemError) in
            let old = try? self.folder.bytes(newName)
            try system.rename(name, to: newName, in: folder)
            if let old { set { $0.replaced.append(old) } }
        }
    }

    func forceToDisk(_ file: Int32, in folder: Int32) throws(SystemError) {
        try call("forceToDisk") {
            let size = size(of: file)
            set { state in
                state.syncCount += 1
                state.safeSizes[size.inode] = size.bytes
                state.replaced = []
            }
        }
    }

    func openFile(_ name: String, in folder: Int32) throws(SystemError) -> Int32 {
        try opening("openFile") { () throws(SystemError) in try system.openFile(name, in: folder) }
    }

    func createFile(_ name: String, in folder: Int32) throws(SystemError) -> Int32 {
        try opening("createFile") { () throws(SystemError) in
            let file = try system.createFile(name, in: folder)
            let inode = size(of: file).inode
            set { $0.safeSizes[inode] = 0 }
            return file
        }
    }

    /// Closes the file if the caller gets an error instead of it.
    private func opening(_ name: String, _ body: () throws(SystemError) -> Int32) throws(SystemError) -> Int32 {
        var opened: Int32?
        do {
            return try call(name) { () throws(SystemError) in
                let file = try body()
                opened = file
                return file
            }
        } catch {
            if let opened { _ = close(opened) }
            throw error
        }
    }

    func read(_ file: Int32, from offset: Int, count: Int) throws(SystemError) -> [UInt8] {
        try call("read") { () throws(SystemError) in try system.read(file, from: offset, count: count) }
    }

    func remove(_ name: String, in folder: Int32) throws(SystemError) {
        try call("remove") { () throws(SystemError) in try system.remove(name, in: folder) }
    }
}

/// Named so because `TestDisk` has a method `truncate`.
private func cutFile(_ path: String, _ size: off_t) -> Int32 { truncate(path, size) }

/// One run of the program. Letting go of it is what a crash does: nothing more is written.
final class Program {
    var file: LedgerFile

    init(_ folder: TestFolder, _ calls: any LedgerFileCalls, _ clock: TestClock) {
        file = LedgerFile(path: folder.path, calls: calls, clock: clock.clock)
    }

    var allowsSending: Bool { file.allowsSending }

    func prepare() -> LedgerError? { ledgerError { () throws(LedgerError) in try file.prepare() } }
    func resume() -> LedgerError? { ledgerError { () throws(LedgerError) in try file.resume() } }
    func end(_ id: Int64, _ outcome: SendOutcome) -> LedgerError? {
        ledgerError { () throws(LedgerError) in try file.end(id, outcome) }
    }

    func stop() -> LedgerError? {
        file.requestStop(.owner)
        return prepare()
    }

    func request(_ request: PermitRequest) -> Result<Int64, SendRefusal> {
        do throws(SendRefusal) { return .success(try file.request(request)) } catch { return .failure(error) }
    }

    func recall() -> Result<LedgerMemory, LedgerError> {
        do throws(LedgerError) { return .success(try file.recall()) } catch { return .failure(error) }
    }

    /// Recipients that count for the day.
    func counted() throws -> Int { try file.status().countedToday }
}

func ledgerError(_ body: () throws(LedgerError) -> Void) -> LedgerError? {
    do throws(LedgerError) {
        try body()
        return nil
    } catch {
        return error
    }
}

func addresses(_ range: Range<Int>) throws -> [EmailAddress] {
    try range.map { number in
        let list = ByteBuffer(bytes: "person\(number)@example.com".utf8).withReadableSpan { AddressList(parsing: $0) }
        return try #require(list.mailboxes.first).address
    }
}

func digest(_ number: Int) -> MessageDigest { MessageDigest(SHA256.digest(Array("message \(number)".utf8))) }

struct Limits {
    var message = 10, hour = 20, day = 50, account = 100
}

/// An operation. Without a number it is a new one each time, like a command without a key.
func makeOperation(_ number: Int? = nil, content: Int = 0) -> SubmittedOperation {
    let id = number.map { SHA256.digest(Array("operation \($0)".utf8)) } ?? .random(in: 0 ... .max)
    return SubmittedOperation(id: id, content: SHA256.digest(Array("content \(content)".utf8)), submitted: 1_798_000_000)
}

func makeRequest(
    _ number: Int, recipients: [EmailAddress], agent: String = "support", account: String = "work", limits: Limits = Limits(),
    operation: SubmittedOperation = makeOperation()
) throws -> PermitRequest {
    PermitRequest(
        agent: try .init(agent), account: try AccountName(account), digest: digest(number), recipients: recipients,
        limits: try SendLimits(
            recipients: .anyone, repliesOnly: false, approval: .always, recipientsPerMessage: limits.message,
            recipientsPerHour: limits.hour, recipientsPerDay: limits.day),
        accountLimit: try #require(AccountLimit(recipientsPerDay: limits.account)), operation: operation)
}

func makeRequest(
    _ number: Int, count: Int, agent: String = "support", account: String = "work", limits: Limits = Limits(),
    operation: SubmittedOperation = makeOperation()
) throws -> PermitRequest {
    try makeRequest(number, recipients: try addresses(0..<count), agent: agent, account: account, limits: limits, operation: operation)
}

/// Repeats the same numbers for the same seed.
struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}

let hour = LedgerState.hour, day = LedgerState.day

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
