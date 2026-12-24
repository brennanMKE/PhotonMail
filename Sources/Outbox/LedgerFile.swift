import AuditLog
import MailCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Every call of the ledger that reaches the disk. Tests make each of them fail.
protocol LedgerFileCalls: FileCalls {
    func openFile(_ name: String, in folder: Int32) throws(SystemError) -> Int32
    /// Fails if there is a file with this name.
    func createFile(_ name: String, in folder: Int32) throws(SystemError) -> Int32
    /// At most `count` bytes, and none only at the end of the file.
    func read(_ file: Int32, from offset: Int, count: Int) throws(SystemError) -> [UInt8]
    /// Does nothing if there is no such file.
    func remove(_ name: String, in folder: Int32) throws(SystemError)
}

extension SystemFileCalls: LedgerFileCalls {
    func openFile(_ name: String, in folder: Int32) throws(SystemError) -> Int32 {
        try checked(openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC))
    }

    func createFile(_ name: String, in folder: Int32) throws(SystemError) -> Int32 {
        try checked(openat(folder, name, O_WRONLY | O_CREAT | O_EXCL | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600))
    }

    func read(_ file: Int32, from offset: Int, count: Int) throws(SystemError) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        let length = pread(file, &bytes, count, off_t(offset))
        guard length >= 0 else { throw SystemError(code: errno) }
        return Array(bytes.prefix(length))
    }

    func remove(_ name: String, in folder: Int32) throws(SystemError) {
        if unlinkat(folder, name, 0) != 0, errno != ENOENT { throw SystemError(code: errno) }
    }

    private func checked(_ result: Int32) throws(SystemError) -> Int32 {
        guard result >= 0 else { throw SystemError(code: errno) }
        return result
    }
}

/// The ledger's file and what it says. Every call blocks. ``SendLedger`` is its only user.
///
/// - The folder is locked from the first use to the end, so no other process can count beside this one.
/// - A permit's record is on the disk before ``request(_:)`` returns.
/// - After any failure the file is given up, and the next call reads it again. So there is one way back
///   from a full disk, a crash and a power cut: read, check, and write a new file.
/// - The file is only added to. Reading it never repairs it: the new file takes its place in one step.
struct LedgerFile: ~Copyable {
    static let name = "ledger"
    /// Becomes ``name`` once it is complete and on the disk. What a crash leaves of it has no meaning.
    static let newName = "ledger.new"
    /// Far more than a ledger can need, because the ceiling limits how many permits are remembered.
    static let sizeLimit = 8 * 1024 * 1024
    /// A new file is written after this many lines.
    static let addedLimit = 1000

    /// How far this process has written.
    private struct Position {
        var ledger: [UInt8]
        var generation: Int64
        var lineCount: Int
    }

    private let path: String
    private let calls: any LedgerFileCalls
    private let clock: LedgerClock

    private var folder: Descriptor?
    /// The open file, as it was after the last write. Set exactly when `state` is.
    private var file: Descriptor?
    private var fileStatus: stat?
    private(set) var state: LedgerState?
    private var checksum = LedgerText.Checksum()
    private var lineCount = 0

    /// Known to be on the disk. An older file is a copy that somebody put back.
    private var written: Position?
    /// Permits that somebody holds.
    private var held: Set<Int64> = []
    /// Ends that aren't on the disk yet.
    private var ends: [Int64: SendOutcome] = [:]
    /// The stop switch is on, but not on the disk yet.
    private var pendingStop: StopReason?

    init(path: String, calls: any LedgerFileCalls, clock: LedgerClock) {
        self.path = path
        self.calls = calls
        self.clock = clock
    }

    /// Whether a send may go on: the ledger works and the switch is off.
    var allowsSending: Bool {
        guard let state else { return false }
        return state.stop == nil && pendingStop == nil
    }

    // MARK: What the owner's task asks for

    /// Makes the first file. The only place that does.
    mutating func create() throws(LedgerError) {
        try openFolder()
        guard try status(of: Self.name) == nil else { throw .alreadyExists }
        let reading = clock.read()
        let empty = LedgerState(start: .init(
            ledger: RandomID.bytes(), generation: 0, nextID: 1, time: 0, boot: reading.boot, elapsed: max(0, reading.elapsed),
            lineCount: 0, secret: .random()))
        try writeNew(empty, ending: [])
    }

    /// What the run before left behind. For the start of the program, before anything else is asked for.
    ///
    /// It writes nothing, so it works with a full disk too. Only a file of the first version has to be written
    /// anew, because it has no secret yet.
    mutating func recall() throws(LedgerError) -> LedgerMemory {
        if state == nil {
            let (read, lineCount) = try readState()
            if let secret = read.start.secret {
                // So that no other ledger is taken later, because its secret would be another.
                if written == nil { written = Position(ledger: read.start.ledger, generation: read.start.generation, lineCount: lineCount) }
                return LedgerMemory(secret: secret, sends: read.sends)
            }
            try load()
        }
        guard let state, let secret = state.start.secret else { throw .missing }
        return LedgerMemory(secret: secret, sends: state.sends)
    }

    /// Reads the ledger if that is needed, and writes down what is still waiting for it.
    mutating func prepare() throws(LedgerError) {
        if state == nil { try load() } else { try checkFiles() }
        guard let state else { throw .missing }
        let now = state.now(clock.read())
        var records: [LedgerRecord] = []
        if let pendingStop, state.stop == nil { records.append(.stop(time: now, pendingStop)) }
        for (id, outcome) in ends.sorted(by: { $0.key < $1.key }) where state.openEntry(id) != nil {
            records.append(.end(id: id, time: now, outcome))
        }
        if !records.isEmpty { try add(records) }
        pendingStop = nil
        ends = [:]
    }

    /// Throws what ``request(_:)`` would throw now, and counts nothing. A request over a limit is noted as
    /// one, so that an agent that keeps asking turns the stop switch on.
    mutating func check(_ request: PermitRequest) throws(SendRefusal) {
        do throws(LedgerError) { try prepare() } catch { throw .ledger(error) }
        guard let state else { throw .ledger(.missing) }
        try refuse(request, state, at: state.now(clock.read()))
    }

    private mutating func refuse(_ request: PermitRequest, _ state: LedgerState, at now: Int64) throws(SendRefusal) {
        if let refusal = state.refusal(of: request, at: now) {
            if case .overLimit = refusal {
                do throws(LedgerError) { try addHit(state, at: now) } catch { throw .ledger(error) }
            }
            throw refusal
        }
    }

    /// Counts the recipients and returns the number of a new permit, which the caller now holds.
    mutating func request(_ request: PermitRequest) throws(SendRefusal) -> Int64 {
        do throws(LedgerError) { try prepare() } catch { throw .ledger(error) }
        guard let state else { throw .ledger(.missing) }
        let reading = clock.read()
        let now = state.now(reading)
        try refuse(request, state, at: now)
        let id = state.nextID
        let permit = LedgerRecord.Permit(
            id: id, time: now, wall: max(0, reading.wall), count: Int64(request.recipients.count), digest: request.digest,
            agent: Array(request.agent.text.utf8), account: Array(request.account.description.utf8), operation: request.operation)
        do throws(LedgerError) {
            try add([.permit(permit)])
        } catch {
            // The record may be in the file all the same. Nobody got the permit.
            ends[id] = .notSent
            throw .ledger(error)
        }
        held.insert(id)
        return id
    }

    /// If it throws, the outcome is written later. If the program ends before that, it is unknown.
    mutating func end(_ id: Int64, _ outcome: SendOutcome) throws(LedgerError) {
        note([id: outcome])
        try prepare()
    }

    /// The same without a write now.
    mutating func note(_ outcomes: [Int64: SendOutcome]) {
        for (id, outcome) in outcomes where held.remove(id) != nil { ends[id] = outcome }
    }

    /// Holds from now on, even if writing it down fails.
    mutating func requestStop(_ reason: StopReason) { pendingStop = pendingStop ?? reason }

    /// The owner's call. The hits so far are forgotten, the recipients aren't. If it throws, the switch
    /// stays on.
    mutating func resume() throws(LedgerError) {
        try prepare()
        guard let state, let reason = state.stop else { return }
        do throws(LedgerError) {
            try add([.resume(time: state.now(clock.read()))])
        } catch {
            // The record may be in the file all the same. Then the switch is turned on again.
            pendingStop = reason
            throw error
        }
    }

    mutating func status() throws(LedgerError) -> LedgerStatus {
        try prepare()
        guard let state else { throw .missing }
        return state.status(at: state.now(clock.read()))
    }

    /// Notes the time, so that it counts even if the machine is started again, and unlocks the folder.
    mutating func close() {
        if (try? prepare()) != nil, let state { try? add([.time(state.now(clock.read()))]) }
        giveUp()
        folder = nil
    }

    private mutating func addHit(_ state: LedgerState, at now: Int64) throws(LedgerError) {
        if state.nextHitStops(at: now) {
            pendingStop = .limits
            try add([.stop(time: now, .limits)])
            pendingStop = nil
        } else {
            try add([.hit(time: now)])
        }
    }

    // MARK: Reading

    /// The state and the number of lines of the file as it is now.
    private mutating func readState() throws(LedgerError) -> (LedgerState, Int) {
        try openFolder()
        let bytes = try readFile()
        let state = try Self.read(bytes)
        if let written {
            guard state.0.start.ledger == written.ledger,
                  (state.0.start.generation, state.1) >= (written.generation, written.lineCount) else { throw .olderCopy }
        }
        return state
    }

    private mutating func load() throws(LedgerError) {
        let state = try readState()
        // Whoever held the others is gone.
        let abandoned = state.0.entries.lazy.filter { $0.outcome == nil }.map(\.permit.id)
            .filter { [held, ends] in !held.contains($0) && ends[$0] == nil }
        try writeNew(state.0, ending: Set(abandoned))
    }

    private func readFile() throws(LedgerError) -> [UInt8] {
        guard try status(of: Self.name) != nil else { throw .missing }
        let folder = folderNumber
        let file = Descriptor(raw: try step(.openFile) { () throws(SystemError) in try calls.openFile(Self.name, in: folder) })
        let status = try status(of: file)
        guard file.isPrivateFile(status) else { throw .notPrivate }
        guard status.st_size <= Self.sizeLimit else { throw .damaged(.tooLarge) }
        var bytes: [UInt8] = []
        while bytes.count < Int(status.st_size) {
            let piece = try step(.read) { () throws(SystemError) in
                try calls.read(file.raw, from: bytes.count, count: Int(status.st_size) - bytes.count)
            }
            guard !piece.isEmpty else { throw .system(.read, code: EIO) }
            bytes += piece
        }
        return bytes
    }

    /// The state and the number of lines.
    static func read(_ bytes: [UInt8]) throws(LedgerError) -> (LedgerState, Int) {
        var rest = bytes[...]
        var checksum = LedgerText.Checksum()
        guard !rest.isEmpty, case .record(.start(let start)) = LedgerText.next(in: &rest, after: &checksum) else {
            throw .damaged(.start)
        }
        var state = LedgerState(start: start)
        var lineCount = 1
        reading: while !rest.isEmpty {
            switch LedgerText.next(in: &rest, after: &checksum) {
            case .record(let record):
                guard state.apply(record, isSnapshot: lineCount <= start.lineCount) else { throw .damaged(.line(lineCount + 1)) }
                lineCount += 1
            case .cutShort:
                // Its write never finished, so nobody got a permit for it.
                break reading
            case .damaged:
                throw .damaged(.line(lineCount + 1))
            }
        }
        // The first part was on the disk before the file got its name, so nothing can be missing.
        guard lineCount > start.lineCount else { throw .damaged(.incomplete) }
        return (state, lineCount)
    }

    // MARK: Writing

    /// Adds the records and forces them onto the disk, or throws and gives the file up.
    private mutating func add(_ records: [LedgerRecord]) throws(LedgerError) {
        if let state, lineCount - Int(state.start.lineCount) + records.count > Self.addedLimit {
            try writeNew(state, ending: [])
        }
        guard var next = state, let raw = file?.raw, let size = fileStatus.map({ Int($0.st_size) }) else { throw .missing }
        var bytes: [UInt8] = []
        var newChecksum = checksum
        for record in records {
            precondition(next.apply(record), "a record doesn't fit the ledger")
            bytes += LedgerText.line(record, after: &newChecksum)
        }
        do throws(LedgerError) {
            try write(bytes, to: raw)
            let status = try status(ofFile: raw)
            // Anything else in the file isn't ours.
            guard Int(status.st_size) == size + bytes.count else { throw .replaced }
            fileStatus = status
        } catch {
            giveUp()
            throw error
        }
        state = next
        checksum = newChecksum
        lineCount += records.count
        noteWritten()
    }

    /// Writes a file with everything that `old` has, and puts it in the place of the one before.
    /// Until the rename the old file is untouched, and after it both have the same counts.
    private mutating func writeNew(_ old: LedgerState, ending: Set<Int64>) throws(LedgerError) {
        giveUp()
        var (start, records) = old.snapshot(at: clock.read(), ending: ending)
        // Only for a file of the first version. Nobody has seen this secret until the file is on the disk.
        start.secret = start.secret ?? .random()
        var next = LedgerState(start: start)
        var newChecksum = LedgerText.Checksum()
        var bytes = LedgerText.line(.start(start), after: &newChecksum)
        for record in records {
            precondition(next.apply(record, isSnapshot: true), "a record doesn't fit the new ledger")
            bytes += LedgerText.line(record, after: &newChecksum)
        }
        let folder = folderNumber
        try step(.remove) { () throws(SystemError) in try calls.remove(Self.newName, in: folder) }
        let new = Descriptor(raw: try step(.create) { () throws(SystemError) in try calls.createFile(Self.newName, in: folder) })
        try write(bytes, to: new.raw)
        try step(.rename) { () throws(SystemError) in try calls.rename(Self.newName, to: Self.name, in: folder) }
        // Before anything is added: a power cut must not bring the old file back.
        try step(.forceToDisk) { () throws(SystemError) in try calls.forceToDisk(new.raw, in: folder) }
        fileStatus = try status(of: new)
        file = consume new
        state = next
        checksum = newChecksum
        lineCount = records.count + 1
        noteWritten()
    }

    private func write(_ bytes: [UInt8], to file: Int32) throws(LedgerError) {
        let folder = folderNumber
        var count = 0
        while count < bytes.count {
            let more = try step(.write) { () throws(SystemError) in try calls.write(bytes[count...], to: file) }
            guard more > 0 else { throw .system(.write, code: EIO) }
            count += more
        }
        try step(.forceToDisk) { () throws(SystemError) in try calls.forceToDisk(file, in: folder) }
    }

    private mutating func noteWritten() {
        guard let state else { return }
        written = Position(ledger: state.start.ledger, generation: state.start.generation, lineCount: lineCount)
    }

    /// The next call reads the file again.
    private mutating func giveUp() {
        file = nil
        fileStatus = nil
        state = nil
    }

    // MARK: The folder

    private var folderNumber: Int32 {
        switch folder {
        case .some(let folder): folder.raw
        case nil: -1
        }
    }

    /// Opens and locks the folder, unless that is done.
    private mutating func openFolder() throws(LedgerError) {
        if folder != nil { return try checkFolder() }
        let opened: Descriptor
        do {
            opened = try Descriptor(privateFolder: path, forbidden: 0o077)
        } catch {
            switch error {
            case .notPrivate: throw .notPrivate
            case .cannotOpen(let code): throw .system(.openFolder, code: code)
            case .cannotInspect(let code): throw .system(.inspect, code: code)
            }
        }
        // Never waits. The folder is locked, not a file in it, because a file can be deleted.
        guard flock(opened.raw, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            throw code == EWOULDBLOCK ? .inUse : .system(.lock, code: code)
        }
        folder = consume opened
        try checkFolder()
    }

    /// Checks that the path still leads to the locked folder.
    private mutating func checkFolder() throws(LedgerError) {
        var current = stat()
        let found = lstat(path, &current) == 0
        guard found, let locked = try folderStatus(), locked.isSameFile(as: current),
              current.st_uid == geteuid(), current.st_mode & 0o077 == 0, !AccessList.opens(folderNumber)
        else {
            giveUp()
            folder = nil
            throw .replaced
        }
    }

    /// Checks that nobody touched the file since the last write.
    private mutating func checkFiles() throws(LedgerError) {
        try checkFolder()
        guard let expected = fileStatus, let current = try status(of: Self.name), current.isSameFile(as: expected),
              current.st_size == expected.st_size, isPrivate(current)
        else {
            giveUp()
            throw .replaced
        }
    }

    /// - Parameter status: of the open file.
    private func isPrivate(_ status: stat) -> Bool {
        switch file {
        case .some(let file): file.isPrivateFile(status)
        case nil: false
        }
    }

    private func folderStatus() throws(LedgerError) -> stat? {
        guard folder != nil else { return nil }
        return try status(ofFile: folderNumber)
    }

    private func status(of file: borrowing Descriptor) throws(LedgerError) -> stat { try status(ofFile: file.raw) }

    private func status(ofFile raw: Int32) throws(LedgerError) -> stat {
        var status = stat()
        guard fstat(raw, &status) == 0 else { throw .system(.inspect, code: errno) }
        return status
    }

    private func status(of name: String) throws(LedgerError) -> stat? {
        var status = stat()
        if fstatat(folderNumber, name, &status, AT_SYMLINK_NOFOLLOW) == 0 { return status }
        guard errno == ENOENT else { throw .system(.inspect, code: errno) }
        return nil
    }

    private func step<T>(_ step: LedgerError.Step, _ body: () throws(SystemError) -> T) throws(LedgerError) -> T {
        do { return try body() } catch { throw .system(step, code: error.code) }
    }
}
