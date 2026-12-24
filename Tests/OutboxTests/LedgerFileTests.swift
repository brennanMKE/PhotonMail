import AuditLog
import Foundation
import MailCore
@testable import Outbox
import Policy
import Testing

@Suite(.timeLimit(.minutes(2))) struct LedgerFileTests {
    let folder: TestFolder
    let disk: TestDisk
    let clock = TestClock()

    init() throws {
        folder = try TestFolder()
        disk = TestDisk(folder)
    }

    private func start() -> Program { Program(folder, disk, clock) }

    /// A ledger with three messages: sent, unknown, and one whose permit nobody ended. 9 recipients.
    private func makeLedger() throws -> Program {
        let program = start()
        try program.file.create()
        for (number, count) in [(1, 2), (2, 3), (3, 4)] {
            let id = try program.request(try makeRequest(number, count: count)).get()
            clock.advance(1000)
            if number < 3 { #expect(program.end(id, number == 1 ? .sent : .unknown) == nil) }
        }
        return program
    }

    // MARK: The first file, and a missing one

    @Test func onlyCreatingMakesALedger() throws {
        let program = start()
        #expect(program.prepare() == .missing)
        #expect(program.request(try makeRequest(1, count: 1)) == .failure(.ledger(.missing)))
        #expect(!program.allowsSending)
        let names = try folder.names
        #expect(names == [])
        try program.file.create()
        #expect(ledgerError { () throws(LedgerError) in try program.file.create() } == .alreadyExists)
        let mode = try FileManager.default.attributesOfItem(atPath: folder.path())[.posixPermissions] as? Int
        #expect(mode == 0o600)
        #expect(program.request(try makeRequest(1, count: 1)) == .success(1))
    }

    @Test func creatingNeverReplacesAnything() throws {
        try folder.write([], mode: 0o600)
        let program = start()
        #expect(ledgerError { () throws(LedgerError) in try program.file.create() } == .alreadyExists)
        #expect(program.prepare() == .damaged(.start))
    }

    /// Each call goes wrong in turn. Afterwards there is a whole ledger or none.
    @Test func creatingThatFailsCanBeRepeated() throws {
        for number in 1...20 {
            try? FileManager.default.removeItem(atPath: folder.path())
            for fault in [TestDisk.Fault.fail, .failAfter, .crash(after: 0), .crash(after: 50)] {
                try? FileManager.default.removeItem(atPath: folder.path())
                disk.plan(fault, inCalls: number)
                let program = start()
                let error = ledgerError { () throws(LedgerError) in try program.file.create() }
                program.file = LedgerFile(path: "", calls: disk, clock: clock.clock)
                disk.reset()
                if error == nil { return #expect(number > 5) }
                let next = start()
                if next.prepare() == .missing { try next.file.create() }
                #expect(next.request(try makeRequest(1, count: 1)) == .success(1))
            }
        }
        Issue.record("creating a ledger takes too many calls")
    }

    @Test func aDeletedFileStopsSending() throws {
        let program = try makeLedger()
        #expect(program.allowsSending)
        try FileManager.default.removeItem(atPath: folder.path())
        #expect(program.request(try makeRequest(4, count: 1)) == .failure(.ledger(.replaced)))
        #expect(!program.allowsSending)
        for number in 5...6 { #expect(program.request(try makeRequest(number, count: 1)) == .failure(.ledger(.missing))) }
        // A new one isn't taken while this process knows that there was another.
        let other = try TestFolder()
        let setup = Program(other, TestDisk(other), clock)
        try setup.file.create()
        try folder.write(try other.bytes())
        #expect(program.prepare() == .olderCopy)
        let names = try folder.names
        #expect(names == [LedgerFile.name])
    }

    @Test func anOlderCopyIsRefusedWhileRunning() throws {
        let program = start()
        try program.file.create()
        #expect(program.request(try makeRequest(1, count: 1)) == .success(1))
        let old = try folder.bytes()
        #expect(program.request(try makeRequest(2, count: 1)) == .success(2))
        let new = try folder.bytes()
        try FileManager.default.removeItem(atPath: folder.path())
        try folder.write(old)
        #expect(program.prepare() == .replaced)
        #expect(program.prepare() == .olderCopy)
        #expect(program.prepare() == .olderCopy)
        try folder.write(new)
        #expect(program.prepare() == nil)
        let counted = try program.counted()
        #expect(counted == 2)
    }

    @Test func aMovedFolderStopsSending() throws {
        let program = try makeLedger()
        try FileManager.default.moveItem(atPath: folder.path, toPath: folder.path + "-moved")
        #expect(program.prepare() == .replaced)
        #expect(program.prepare() == .system(.openFolder, code: ENOENT))
        try folder.create()
        #expect(program.prepare() == .missing)
        try folder.remove()
        try FileManager.default.moveItem(atPath: folder.path + "-moved", toPath: folder.path)
        #expect(program.prepare() == .replaced)
        let counted = try program.counted()
        #expect(counted == 9)
    }

    // MARK: Who can reach it

    @Test func aSecondProcessIsRefusedUntilTheFirstEnds() throws {
        var first: Program? = try makeLedger()
        let second = start()
        for _ in 0..<2 { #expect(second.request(try makeRequest(4, count: 1)) == .failure(.ledger(.inUse))) }
        #expect(ledgerError { () throws(LedgerError) in try second.file.create() } == .inUse)
        #expect(first?.request(try makeRequest(4, count: 1)) == .success(4))
        first = nil
        #expect(second.request(try makeRequest(5, count: 10)) == .success(5))
        let counted = try second.counted()
        #expect(counted == 20)
    }

    @Test(arguments: [0o750, 0o705, 0o777, 0o710]) func aFolderOpenToOthersIsRefused(mode: Int) throws {
        let program = try makeLedger()
        try folder.setMode(mode, of: folder.path)
        #expect(program.prepare() == .replaced)
        #expect(program.prepare() == .notPrivate)
        try folder.setMode(0o700, of: folder.path)
        #expect(program.prepare() == nil)
    }

    @Test func aFileOpenToOthersIsRefused() throws {
        let program = try makeLedger()
        try folder.setMode(0o640, of: folder.path())
        #expect(program.prepare() == .replaced)
        #expect(program.prepare() == .notPrivate)
        #expect(start().prepare() == .inUse)
    }

    #if canImport(Darwin)
    /// The mode doesn't show these. A running ledger notices them as it notices another mode.
    @Test(arguments: [true, false]) func accessControlLists(isFolder: Bool) throws {
        let program = try makeLedger()
        let path = isFolder ? folder.path : folder.path()
        try setAccessList("deny:delete", of: path)
        #expect(program.prepare() == nil)
        for entry in ["allow:read", "allow:write"] {
            try setAccessList(entry, of: path)
            #expect(program.request(try makeRequest(4, count: 1)) == .failure(.ledger(.replaced)))
            #expect(!program.allowsSending)
            for _ in 0..<2 { #expect(program.prepare() == .notPrivate) }
            #expect(start().prepare() == (isFolder ? .notPrivate : .inUse))
            try setAccessList(nil, of: path)
            #expect(program.prepare() == nil)
        }
        let counted = try program.counted()
        #expect(counted == 9)
    }

    @Test func aFirstLedgerIsNotMadeInAFolderWithAList() throws {
        try setAccessList("allow:read", of: folder.path)
        #expect(ledgerError { () throws(LedgerError) in try start().file.create() } == .notPrivate)
        let names = try folder.names
        #expect(names == [])
    }
    #endif

    @Test func linksAreNotFollowed() throws {
        do { _ = try makeLedger() }
        let other = try TestFolder()
        try FileManager.default.createSymbolicLink(atPath: other.path("folder"), withDestinationPath: folder.path)
        let linked = LedgerFile(path: other.path("folder"), calls: disk, clock: clock.clock)
        let program = start()
        program.file = linked
        #expect(program.prepare() == .notPrivate)

        try FileManager.default.moveItem(atPath: folder.path(), toPath: folder.path("target"))
        try FileManager.default.createSymbolicLink(atPath: folder.path(), withDestinationPath: folder.path("target"))
        #expect(start().prepare() == .system(.openFile, code: ELOOP))
        try FileManager.default.removeItem(atPath: folder.path())
        try FileManager.default.linkItem(atPath: folder.path("target"), toPath: folder.path())
        #expect(start().prepare() == .notPrivate)
    }

    @Test func noFileStaysOpenAfterAFailure() throws {
        func openCount() -> Int { (0..<Int32(2048)).count { fcntl($0, F_GETFD) >= 0 } }
        try folder.setMode(0o755, of: folder.path)
        let before = openCount()
        for _ in 0..<400 { #expect(start().prepare() == .notPrivate) }
        // Other tests open files at the same time.
        #expect(openCount() < before + 200)
    }

    // MARK: Order on the disk

    @Test func aPermitExistsOnlyAfterItsRecordIsOnTheDisk() throws {
        let program = start()
        try program.file.create()
        #expect(program.prepare() == nil)
        let before = disk.log.count
        #expect(program.request(try makeRequest(1, count: 1)) == .success(1))
        #expect(disk.log.dropFirst(before).map(\.name) == ["write", "forceToDisk"])
        disk.plan(.fail, inCalls: 2)
        #expect(program.request(try makeRequest(2, count: 1)) == .failure(.ledger(.system(.forceToDisk, code: EIO))))
        // Nobody got that permit. Its recipient counts all the same, and the message may be tried again.
        #expect(program.request(try makeRequest(2, count: 1)) == .success(3))
        let status = try program.file.status()
        #expect(status.countedToday == 3)
        #expect(status.unknown == [])
    }

    @Test func aNewFileIsOnTheDiskBeforeItTakesTheOldOnesPlace() throws {
        do { _ = try makeLedger() }
        let before = disk.log.count
        #expect(start().prepare() == nil)
        #expect(disk.log.dropFirst(before).map(\.name)
            == ["openFile", "read", "remove", "createFile", "write", "forceToDisk", "rename", "forceToDisk"])
    }

    @Test func theRealCallsWork() throws {
        let program = Program(folder, SystemFileCalls(), clock)
        try program.file.create()
        #expect(program.request(try makeRequest(1, count: 2)) == .success(1))
        #expect(program.end(1, .sent) == nil)
        program.file.close()
        let next = Program(folder, SystemFileCalls(), clock)
        let counted = try next.counted()
        #expect(counted == 2)
    }

    // MARK: Crashes

    /// Stops the program in every call, and in every byte of every write, of a short story. Afterwards the
    /// next run counts at least the permits that somebody got.
    @Test func aCrashAtAnyPointLosesNoCount() throws {
        /// Returns the recipients of the permits it got, and whether the switch was turned on.
        func story(_ program: Program) throws -> (counted: Int, isStopped: Bool) {
            var counted = 0
            func ask(_ number: Int, _ count: Int) throws -> Int64? {
                guard case .success(let id) = program.request(try makeRequest(number, count: count)) else { return nil }
                counted += count
                return id
            }
            guard let first = try ask(1, 1), program.end(first, .sent) == nil, try ask(2, 2) != nil else { return (counted, false) }
            let isStopped = program.stop() == nil
            return (counted, isStopped)
        }

        let setup = start()
        try setup.file.create()
        setup.file.close()
        let original = try folder.bytes()
        let before = disk.log.count
        _ = try story(start())
        let calls = Array(disk.log.dropFirst(before))
        #expect(calls.count { $0.name == "write" } == 5)

        var random = SeededGenerator(state: 1)
        for (index, call) in calls.enumerated() {
            for bytes in call.name == "write" ? Array(0...call.size) : [0, 1] {
                for losesPower in [false, true] {
                    try? FileManager.default.removeItem(atPath: folder.path())
                    try folder.write(original)
                    disk.reset()
                    // The file came from somewhere else, so all of it is safe.
                    disk.set { $0.replaced = [] }
                    disk.plan(.crash(after: bytes), inCalls: index + 1)
                    let result = try story(start())
                    #expect(disk.isDead)
                    // Only after the rename: before it the old file wasn't written to.
                    if losesPower, index > 6 { try disk.losePower(using: &random) }
                    disk.reset()
                    let next = start()
                    let status = try next.file.status()
                    let place = "call \(index) (\(call.name)), \(bytes) bytes, power \(losesPower)"
                    #expect(status.countedToday >= result.counted && status.countedToday <= 3, "\(place)")
                    #expect(!result.isStopped || status.stop == .owner, "\(place)")
                }
            }
        }
    }

    @Test func anOpenPermitBecomesUnknownAndIsNotSentAgain() throws {
        do { _ = try makeLedger() }
        let next = start()
        let status = try next.file.status()
        #expect(status.countedToday == 9)
        #expect(status.unknown.map(\.recipientCount) == [3, 4])
        #expect(status.unknown.first?.agent == "support")
        #expect(status.unknown.first?.account == "work")
        #expect(status.unknown.first?.time == 1_798_000_001)
        #expect(next.request(try makeRequest(3, count: 4)) == .failure(.alreadyTried(.unknown)))
        #expect(next.request(try makeRequest(1, count: 2)) == .failure(.alreadyTried(.sent)))
    }

    @Test func aResultThatCouldNotBeWrittenIsWrittenLater() throws {
        let program = start()
        try program.file.create()
        let id = try program.request(try makeRequest(1, count: 1)).get()
        disk.set { $0.room = 10 }
        #expect(program.end(id, .sent) == .system(.write, code: ENOSPC))
        #expect(!program.allowsSending)
        #expect(program.request(try makeRequest(2, count: 1)) == .failure(.ledger(.system(.write, code: ENOSPC))))
        disk.set { $0.room = nil }
        #expect(program.request(try makeRequest(1, count: 1)) == .failure(.alreadyTried(.sent)))
        #expect(program.allowsSending)
    }

    @Test(arguments: [0, 1, 100, 300, 500]) func aFullDiskStopsSendingUntilThereIsRoom(room: Int) throws {
        let program = try makeLedger()
        disk.set { $0.room = room }
        var granted = 0
        for number in 10..<15 where (try? program.request(makeRequest(number, count: 1)).get()) != nil { granted += 1 }
        #expect(granted <= 2)
        #expect(!program.allowsSending)
        disk.set { $0.room = nil }
        #expect(program.request(try makeRequest(20, count: 1)).map { _ in true } == .success(true))
        let counted = try program.counted()
        // Refused requests may count too, if their record reached the file.
        #expect((10 + granted...15).contains(counted))
    }

    @Test func shortWritesAreContinued() throws {
        disk.set { $0.longestWrite = 7 }
        do { _ = try makeLedger() }
        let counted = try start().counted()
        #expect(counted == 9)
    }

    /// Other permits stay open when the file is read again after a failure.
    @Test func aFailureDoesNotEndOtherPermits() throws {
        let program = start()
        try program.file.create()
        let first = try program.request(try makeRequest(1, count: 1)).get()
        disk.plan(.fail, inCalls: 1)
        #expect(program.request(try makeRequest(2, count: 1)) == .failure(.ledger(.system(.write, code: EIO))))
        #expect(program.prepare() == nil)
        #expect(program.end(first, .sent) == nil)
        let status = try program.file.status()
        #expect(status.unknown == [])
        #expect(program.request(try makeRequest(1, count: 1)) == .failure(.alreadyTried(.sent)))
    }

    // MARK: Damage

    /// Any single byte that changes is noticed, or at least takes nothing away.
    @Test func aChangedByteIsNoticed() throws {
        do { _ = try makeLedger() }
        let bytes = try folder.bytes()
        for index in bytes.indices {
            for new in [bytes[index] ^ 1, bytes[index] ^ 0x80, 0, 0x0A, 0x20, 0x30] where new != bytes[index] {
                var damaged = bytes
                damaged[index] = new
                let error = ledgerError { () throws(LedgerError) in _ = try LedgerFile.read(damaged) }
                guard case .damaged = error else {
                    Issue.record("byte \(index) as \(new) isn't noticed")
                    continue
                }
            }
        }
    }

    /// A file cut short is taken for a crash if the cut is in the last line, or between lines that were
    /// added. Then exactly the lines before the cut count.
    @Test func aFileCutShortKeepsEveryWholeLine() throws {
        do { _ = try makeLedger() }
        // Three lines of a new file, then two that were added.
        let program = start()
        #expect(program.request(try makeRequest(4, count: 5)) == .success(4))
        #expect(program.request(try makeRequest(5, count: 1)) == .success(5))
        let bytes = try folder.bytes()
        let ends = bytes.indices.filter { bytes[$0] == 0x0A }
        let whole = ends[ends.count - 3]
        for size in 0..<bytes.count {
            let result: Result<Int, LedgerError>
            do throws(LedgerError) {
                result = .success(try LedgerFile.read(Array(bytes[..<size])).0.status(at: 0).countedToday)
            } catch { result = .failure(error) }
            if size < whole {
                guard case .failure(.damaged) = result else {
                    Issue.record("a cut at \(size) in the first part isn't noticed")
                    continue
                }
            } else {
                // Without its line end, a line is still whole.
                #expect(result == .success(size >= ends[ends.count - 1] ? 15 : size >= ends[ends.count - 2] ? 14 : 9))
            }
        }
    }

    @Test func linesOutOfPlaceAreNoticed() throws {
        do { _ = try makeLedger() }
        let lines = try folder.bytes().split(separator: 0x0A).map { Array($0) + [0x0A] }
        for index in lines.indices.dropLast() {
            var missing = lines
            missing.remove(at: index)
            #expect(throws: LedgerError.self) { try LedgerFile.read(missing.flatMap(\.self)) }
            var swapped = lines
            swapped.swapAt(index, index + 1)
            #expect(throws: LedgerError.self) { try LedgerFile.read(swapped.flatMap(\.self)) }
            #expect(throws: LedgerError.self) { try LedgerFile.read((lines[...index] + lines[index...]).flatMap(\.self)) }
        }
    }

    @Test func damageStopsSendingAndTheFileStaysAsItIs() throws {
        do { _ = try makeLedger() }
        var bytes = try folder.bytes()
        bytes[bytes.count / 2] ^= 1
        try folder.write(bytes)
        let program = start()
        for number in 10...12 {
            guard case .failure(.ledger(.damaged(.line))) = program.request(try makeRequest(number, count: 1)) else {
                Issue.record("damage isn't noticed")
                continue
            }
        }
        #expect(!program.allowsSending)
        let after = try folder.bytes()
        #expect(after == bytes)
    }

    @Test func zerosAtTheEndAreDamage() throws {
        do { _ = try makeLedger() }
        let bytes = try folder.bytes()
        #expect(ledgerError { () throws(LedgerError) in _ = try LedgerFile.read(bytes + [0, 0, 0]) } == .damaged(.line(7)))
    }

    @Test func aFileThatIsTooLargeIsNotRead() throws {
        try folder.write([])
        #expect(truncate(folder.path(), off_t(LedgerFile.sizeLimit) + 1) == 0)
        #expect(start().prepare() == .damaged(.tooLarge))
    }

    // MARK: Staying small

    @Test func theFileIsWrittenAnewNowAndThen() throws {
        let program = start()
        try program.file.create()
        var largest = 0
        for number in 1...700 {
            let id = try program.request(try makeRequest(number, count: 1)).get()
            #expect(program.end(id, .sent) == nil)
            clock.advance(day / 2 + 1)
            largest = max(largest, try folder.bytes().count)
        }
        #expect(largest < 400_000)
        let generation = program.file.state?.start.generation
        #expect(generation == 2)
        // Remembered for 7 days, and no longer than until the next new file.
        #expect(program.request(try makeRequest(690, count: 1)) == .failure(.alreadyTried(.sent)))
        let next = start()
        program.file.close()
        #expect(next.prepare() == nil)
        let count = next.file.state?.entries.count
        #expect(count == 13)
        #expect(next.request(try makeRequest(1, count: 1)) == .success(701))
    }

    /// With the longest names, and as many messages as the ceiling allows, for all the days it remembers.
    @Test func theLargestLedgerIsFarBelowTheLimit() throws {
        let agent = [UInt8](repeating: 0x61, count: 128)
        var checksum = LedgerText.Checksum()
        let permit = LedgerText.line(
            .permit(.init(id: 1 << 56, time: 1 << 56, wall: 1 << 56, count: 500, digest: digest(1), agent: agent, account: agent,
                          operation: .init(id: digest(1).words, content: digest(1).words, submitted: 1 << 56))),
            after: &checksum)
        let end = LedgerText.line(.end(id: 1 << 56, time: 1 << 56, .notSent), after: &checksum)
        #expect(permit.count < LedgerText.lineLimit)
        #expect((permit.count + end.count) * SendLimits.ceiling * 8 + LedgerFile.addedLimit * permit.count < LedgerFile.sizeLimit)
    }

    @Test func theFileHoldsNoAddress() throws {
        do { _ = try makeLedger() }
        let text = String(decoding: try folder.bytes(), as: UTF8.self)
        #expect(!text.contains("person"))
        #expect(!text.contains("example"))
    }
}
