import Foundation
import MailCore
@testable import Outbox
import Policy
import Testing

/// The same command never sends a second message, whatever happened in between, and the secret that makes this
/// possible is never exchanged.
@Suite(.timeLimit(.minutes(2))) struct RepeatedCommandTests {
    let folder: TestFolder
    let disk: TestDisk
    let clock = TestClock()

    init() throws {
        folder = try TestFolder()
        disk = TestDisk(folder)
    }

    private func start() -> Program { Program(folder, disk, clock) }

    private func makeLedger() throws -> LedgerSecret {
        let program = start()
        try program.file.create()
        return try program.file.recall().secret
    }

    /// The command with this number, with other bytes each time, as if the date were another.
    private func command(_ number: Int, content: Int? = nil, count: Int = 1) throws -> PermitRequest {
        try makeRequest(.random(in: 1_000...1_000_000_000), count: count, operation: makeOperation(number, content: content ?? number))
    }

    // MARK: The same command

    @Test(arguments: [false, true]) func aCommandThatSentIsRefusedAfterARestart(isCrash: Bool) throws {
        let secret = try makeLedger()
        do {
            let program = start()
            for (number, outcome) in [(1, SendOutcome.sent), (2, .unknown), (3, .notSent)] {
                let id = try program.request(try command(number)).get()
                #expect(program.request(try command(number)) == .failure(.repeated(nil, submitted: 1_798_000_000)))
                #expect(program.end(id, outcome) == nil)
            }
            _ = try program.request(try command(4)).get()
            if !isCrash { program.file.close() }
        }
        clock.setWall(error: isCrash ? 400 * 86_400 : -400 * 86_400)
        clock.reboot(origin: 5)
        let next = start()
        let memory = try next.recall().get()
        #expect(memory.secret == secret)
        #expect(memory.sends.map(\.operation) == [1, 2, 4].map { makeOperation($0, content: $0) })
        #expect(memory.sends.map(\.isCertain) == [true, false, false])
        #expect(memory.sends.allSatisfy { $0.agent == "support" && $0.account == "work" })
        #expect(next.request(try command(1)) == .failure(.repeated(.sent, submitted: 1_798_000_000)))
        for number in [2, 4] { #expect(next.request(try command(number)) == .failure(.repeated(.unknown, submitted: 1_798_000_000))) }
        for number in 1...4 { #expect(next.request(try command(number, content: 9)) == .failure(.keyReused)) }
        // Nobody got this one.
        let id = try next.request(try command(3)).get()
        #expect(next.end(id, .sent) == nil)
        #expect(next.request(try command(3)) == .failure(.repeated(.sent, submitted: 1_798_000_000)))
        let counted = try next.counted()
        #expect(counted == 5)
    }

    /// It says what became of the message, also when sending is stopped, and isn't a hit.
    @Test func repeatingIsNoHit() throws {
        _ = try makeLedger()
        let program = start()
        let id = try program.request(try command(1)).get()
        #expect(program.end(id, .sent) == nil)
        for _ in 0..<30 { #expect(program.request(try command(1, count: 11)) == .failure(.repeated(.sent, submitted: 1_798_000_000))) }
        #expect(program.allowsSending)
        #expect(program.stop() == nil)
        #expect(program.request(try command(1)) == .failure(.repeated(.sent, submitted: 1_798_000_000)))
        #expect(program.request(try command(2)) == .failure(.stopped))
    }

    @Test func itIsRememberedForSevenDaysOfRunning() throws {
        _ = try makeLedger()
        let program = start()
        let id = try program.request(try command(1)).get()
        #expect(program.end(id, .sent) == nil)
        for passed in 1...7 {
            clock.advance(day)
            // Each start writes a new file, without what is too old.
            let sends = try Program(folder, disk, clock, after: program).recall().get().sends
            #expect(sends.count == 1, "day \(passed)")
            #expect(program.request(try command(1)) == .failure(.repeated(.sent, submitted: 1_798_000_000)))
        }
        clock.advance(1)
        program.file.close()
        #expect(program.prepare() == nil)
        let count = program.file.state?.entries.count
        #expect(count == 0)
    }

    // MARK: Crashes

    /// Stops the program in every call, and after every byte of every write, of sending one message. If there was a
    /// permit, the message may have gone out, so the next run must know the command. With and without a power cut.
    @Test func aCrashAtAnyStepNeverSendsTheCommandAgain() throws {
        let secret = try makeLedger()
        let original = try folder.bytes()
        /// Whether the message may have gone out, and whether its result was written.
        func send(_ program: Program) throws -> (mayBeSent: Bool, isEnded: Bool) {
            guard case .success = program.recall(), case .success(let id) = program.request(try command(1)) else { return (false, false) }
            let maySend = program.allowsSending
            return (maySend, program.end(id, .sent) == nil)
        }
        let before = disk.log.count
        #expect(try send(start()) == (true, true))
        let calls = Array(disk.log.dropFirst(before))
        #expect(calls.count { $0.name == "write" } == 3)

        var random = SeededGenerator(state: 48)
        var (sent, unsent) = (0, 0)
        for (index, call) in calls.enumerated() {
            for bytes in call.name == "write" ? Array(0...call.size) : [0, 1] {
                for losesPower in [false, true] {
                    try? FileManager.default.removeItem(atPath: folder.path())
                    try folder.write(original)
                    disk.reset()
                    disk.set { $0.replaced = [] }
                    disk.plan(.crash(after: bytes), inCalls: index + 1)
                    let result = try send(start())
                    #expect(disk.isDead)
                    // Only once there is a new file: the old one came from somewhere else.
                    let isNew = try folder.bytes().starts(with: original.prefix(60)) == false
                    if losesPower, isNew { try disk.losePower(using: &random) }
                    disk.reset()
                    let next = start()
                    let place = "call \(index) (\(call.name)), \(bytes) bytes, power \(losesPower)"
                    let memory = try next.recall().get()
                    #expect(memory.secret == secret, "\(place)")
                    let again = next.request(try command(1))
                    if result.mayBeSent {
                        sent += 1
                        #expect(memory.sends.map(\.operation.id) == [makeOperation(1).id], "\(place)")
                        guard case .failure(.repeated(let outcome, _)) = again else {
                            Issue.record("sent again after \(place)")
                            continue
                        }
                        #expect(outcome == .sent || (outcome == .unknown && !result.isEnded), "\(place)")
                    } else {
                        unsent += 1
                        // It may be taken for sent, because nobody can tell. Otherwise it may be tried again.
                        if case .failure(let refusal) = again { #expect(refusal == .repeated(.unknown, submitted: 1_798_000_000), "\(place)") }
                    }
                }
            }
        }
        #expect(sent > 100 && unsent > 100)
    }

    @Test func withAFullDiskNothingIsSentAndTheSecretIsKnown() throws {
        let secret = try makeLedger()
        for room in [0, 100, 700] {
            disk.set { $0.room = room }
            let program = start()
            let before = disk.log.count
            #expect(try program.recall().get().secret == secret)
            // It only reads.
            #expect(disk.log.dropFirst(before).map(\.name) == ["openFile", "read"])
            #expect(!program.allowsSending)
            guard case .failure(.ledger(.system(.write, code: ENOSPC))) = program.request(try command(1)) else {
                Issue.record("a permit without room for its record")
                continue
            }
            disk.set { $0.room = nil }
            let id = try program.request(try command(room + 1)).get()
            #expect(program.end(id, .notSent) == nil)
        }
    }

    // MARK: The secret

    @Test func eachLedgerHasASecretOfItsOwnThatIsNeverShown() throws {
        let secret = try makeLedger()
        let other = try TestFolder()
        let program = Program(other, TestDisk(other), clock)
        try program.file.create()
        #expect(try program.recall().get().secret != secret)
        let text = SHA256.hex(secret.reveal())
        #expect(String(decoding: try folder.bytes(), as: UTF8.self).contains(text))
        var dumped = ""
        dump(try start().recall().get(), to: &dumped)
        dump(LedgerState(start: .init(ledger: [], generation: 0, nextID: 1, time: 0, boot: [], elapsed: 0, lineCount: 0, secret: secret)), to: &dumped)
        let words = secret.reveal()
        for shown in [dumped, "\(secret)", String(reflecting: secret), "\(start().recall())"] {
            #expect(!shown.contains(text) && !shown.contains("\(words[0])"))
        }
        #expect(dumped.contains("LedgerSecret(hidden)"))
    }

    @Test func withoutARightFileThereIsNoSecret() throws {
        #expect(start().recall().error == .missing)
        #expect(try folder.names == [])
        _ = try makeLedger()
        let good = try folder.bytes()

        try folder.setMode(0o640, of: folder.path())
        #expect(start().recall().error == .notPrivate)
        try folder.setMode(0o600, of: folder.path())
        try folder.setMode(0o750, of: folder.path)
        #expect(start().recall().error == .notPrivate)
        try folder.setMode(0o700, of: folder.path)

        // Any change to the line with the secret.
        for index in good.indices {
            var damaged = good
            damaged[index] = damaged[index] == 0x30 ? 0x31 : 0x30
            try folder.write(damaged)
            #expect(start().recall().error == .damaged(.start), "byte \(index)")
            #expect(try folder.bytes() == damaged)
        }
        try folder.write(Array(good.prefix(good.count / 2)))
        #expect(start().recall().error == .damaged(.start))
        try folder.write(good)
        let program = start()
        #expect(program.recall().error == nil)
        #expect(start().recall().error == .inUse)

        // Another ledger, with another secret, in the place of the one that was read.
        let other = try TestFolder()
        try Program(other, TestDisk(other), clock).file.create()
        try folder.write(try other.bytes())
        #expect(program.request(try command(1)) == .failure(.ledger(.olderCopy)))
        #expect(program.recall().error == .olderCopy)
    }

    // MARK: Files of the first version

    /// With 7 recipients: a message that was sent, one with an open permit, and a hit.
    private func firstVersion() -> [UInt8] {
        var checksum = LedgerText.Checksum()
        let name = Array("support".utf8), account = Array("work".utf8)
        let records: [LedgerRecord] = [
            .start(.init(ledger: [7], generation: 3, nextID: 1, time: 0, boot: [1], elapsed: 5_000_000, lineCount: 0)),
            .permit(.init(id: 1, time: 5, wall: 9, count: 3, digest: digest(1), agent: name, account: account)), .end(id: 1, time: 6, .sent),
            .permit(.init(id: 2, time: 7, wall: 9, count: 4, digest: digest(2), agent: name, account: account)), .hit(time: 8),
        ]
        return records.flatMap { LedgerText.line($0, after: &checksum) }
    }

    @Test func aFileOfTheFirstVersionKeepsItsCounts() throws {
        #expect(String(decoding: firstVersion(), as: UTF8.self).contains(" photonmail-ledger-1 07 3 1 0 01 5000000 0 "))
        try folder.write(firstVersion())
        let memory = try start().recall().get()
        #expect(memory.sends.isEmpty)
        let program = start()
        #expect(try program.recall().get().secret == memory.secret)
        let counted = try program.counted()
        #expect(counted == 7)
        #expect(program.file.state?.hits.count == 1)
        #expect(program.request(try makeRequest(1, count: 3)) == .failure(.alreadyTried(.sent)))
        #expect(program.request(try makeRequest(2, count: 4)) == .failure(.alreadyTried(.unknown)))
        let id = try program.request(try command(1)).get()
        #expect(program.end(id, .sent) == nil)
        #expect(program.request(try command(1)) == .failure(.repeated(.sent, submitted: 1_798_000_000)))
    }

    /// Whatever happens while it is replaced, no count is lost, and a secret that was given out stays.
    @Test func replacingAFileOfTheFirstVersionCanFail() throws {
        for number in 1...20 {
            for fault in [TestDisk.Fault.fail, .failAfter, .crash(after: 0), .crash(after: 100)] {
                try? FileManager.default.removeItem(atPath: folder.path())
                try folder.write(firstVersion())
                disk.plan(fault, inCalls: number)
                var given: LedgerSecret?
                do { given = try? start().recall().get().secret }
                disk.reset()
                if given != nil, number > 12 { return }
                let next = start()
                let secret = try next.recall().get().secret
                #expect(given == nil || given == secret)
                let counted = try next.counted()
                #expect(counted == 7)
            }
        }
        Issue.record("reading a ledger takes too many calls")
    }

    @Test func onlyTheNewVersionHasOperations() throws {
        var checksum = LedgerText.Checksum()
        let bytes = LedgerText.line(
            .start(.init(ledger: [7], generation: 3, nextID: 1, time: 0, boot: [1], elapsed: 0, lineCount: 0)), after: &checksum)
            + LedgerText.line(
                .permit(.init(id: 1, time: 5, wall: 9, count: 3, digest: digest(1), agent: [1], account: [1], operation: makeOperation(1))),
                after: &checksum)
        #expect(ledgerError { () throws(LedgerError) in _ = try LedgerFile.read(bytes) } == .damaged(.line(2)))
    }

    // MARK: In the outbox

    @Test func theOutboxSendsACommandOnce() async throws {
        let world = try OutboxWorld()
        func submission(_ stamp: Int, _ content: Int = 1) -> Submission {
            makeSubmission(stamp, operation: makeOperation(1, content: content))
        }
        try await world.run { outbox, _ in
            let id = try await outbox.submit(submission(1)).id
            // Another date, while the first one waits.
            #expect(await outbox.refusalOfSubmitting(submission(2)) == .alreadyWaiting)
            try await outbox.approveAsOwner(id)
            let sender = world.sender()
            // The program ends before the result is written down.
            sender.afterDot = { world.disk.set { $0.isDead = true } }
            _ = try await outbox.send(id, through: sender)
        }
        world.disk.reset()
        try await world.run { outbox, _ in
            #expect(await outbox.refusalOfSubmitting(submission(3)) == .ledger(.repeated(.unknown, submitted: 1_798_000_000)))
            #expect(await outbox.refusalOfSubmitting(submission(4, 2)) == .ledger(.keyReused))
        }
        #expect(world.wire.sent.count == 1)
        #expect(world.recorder.records.suffix(2).map(\.result) == [.refused(.alreadyTried), .refused(.alreadyTried)])
    }
}

extension Program {
    /// Starts once `earlier` has ended in good order. It takes over from there.
    convenience init(_ folder: TestFolder, _ calls: any LedgerFileCalls, _ clock: TestClock, after earlier: Program) {
        earlier.file.close()
        self.init(folder, calls, clock)
    }
}

extension Result {
    fileprivate var error: Failure? {
        if case .failure(let error) = self { error } else { nil }
    }
}
