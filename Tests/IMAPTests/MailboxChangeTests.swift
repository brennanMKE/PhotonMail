import HTTPCore
@testable import IMAP
import MailTestSupport
import MailTransport
import Synchronization
import Testing

/// Changes on the connection that reading uses too.
@Suite(.timeLimit(.minutes(1))) struct MailboxChangeTests {
    typealias Step = ScriptedServer.Step

    static let message = ChangeCommandTests.message
    static let opened: [Step] = [.send("* 3 EXISTS"), .send("* OK [UIDVALIDITY 9] ok"), .reply("OK opened")]
    static let examine: [Step] = [.expectTagged("EXAMINE \"Work\"")] + opened
    static let select: [Step] = [.expectTagged("SELECT \"Work\"")] + opened
    static let search: [Step] = [.expectTagged("UID SEARCH RETURN (COUNT ALL) ALL"), .reply("OK")]
    static let look: [Step] = [.expectTagged("UID FETCH 5 (UID FLAGS)"), .send("* 2 FETCH (UID 5 FLAGS ())"), .reply("OK")]
    static let store: Step = .expectTagged(#"UID STORE 5 +FLAGS (\Seen)"#)
    static let stored: [Step] = [store, .send(#"* 2 FETCH (UID 5 FLAGS (\Seen))"#), .reply("OK")]

    private static func search(_ mailbox: MailboxTests.TestMailbox) async throws {
        _ = try await mailbox.use { try await $0.search([], in: SessionTests.work, limit: 3) }
    }

    private static func setSeen(_ mailbox: MailboxTests.TestMailbox) async throws -> ChangeResult {
        try await mailbox.change { await $0.setFlag(.seen, true, on: message) }
    }

    /// One connection does both, and nothing is read while the folder is open for changing.
    @Test func readingGoesBackToEXAMINE() async throws {
        let script = SessionTests.login + Self.examine + Self.search + Self.select + Self.look + Self.stored + Self.examine + Self.search + Self.search
        try await MailboxTests.run([script]) { mailbox, connector in
            try await Self.search(mailbox)
            let result = try await Self.setSeen(mailbox)
            #expect(result == .done(Self.message))
            try await Self.search(mailbox)
            try await Self.search(mailbox)
            #expect(connector.count == 1)
        }
    }

    /// The same inside one piece of work: look at the message, decide, and change it.
    @Test func aChangeCanReadFirst() async throws {
        let script = SessionTests.login + Self.examine + Self.search + Self.select + Self.look + Self.stored
        try await MailboxTests.run([script]) { mailbox, _ in
            let result = try await mailbox.change { changer in
                _ = try await changer.reader.search([], in: SessionTests.work, limit: 3)
                return await changer.setFlag(.seen, true, on: Self.message)
            }
            #expect(result == .done(Self.message))
        }
    }

    static let brokenChanges: [([Step], Bool)] = [
        ([.expectTagged("SELECT \"Work\""), .drop], false), (select + [.expectTagged("UID FETCH 5 (UID FLAGS)"), .drop], false),
        (select + look + [store, .drop], true), (select + look + [store, .close], true), (select + look + [store, .send("* BYE"), .expectEnd], true),
    ]

    /// A read is repeated on a new connection, and a change never is, not even if nothing was done.
    @Test(arguments: brokenChanges) func aChangeIsNeverRepeated(_ steps: [Step], _ isUncertain: Bool) async throws {
        try await MailboxTests.run([SessionTests.login + steps, SessionTests.login + Self.select + Self.look + Self.stored]) { mailbox, connector in
            let counter = Counter()
            let result = try await mailbox.change { changer in
                counter.add()
                return await changer.setFlag(.seen, true, on: Self.message)
            }
            switch result {
            case .uncertain: #expect(isUncertain)
            case .notDone(let failure):
                #expect(!isUncertain)
                #expect(failure.reason == .interrupted(.connectionLost))
            case .done: Issue.record("done")
            }
            #expect(counter.count == 1)
            #expect(connector.count == 1)
            // The next work gets a new connection at once, and isn't tried on the old one.
            let next = try await Self.setSeen(mailbox)
            #expect(next == .done(Self.message))
            #expect(connector.count == 2)
        }
    }

    /// Also when the work throws instead.
    @Test func workThatThrowsIsNotRepeated() async throws {
        try await MailboxTests.run([SessionTests.login + [.expectTagged("EXAMINE \"Work\""), .drop]]) { mailbox, connector in
            await #expect(throws: SessionError.connectionLost) {
                try await mailbox.change { _ = try await $0.reader.search([], in: SessionTests.work, limit: 3) }
            }
            #expect(connector.count == 1)
        }
    }

    /// A draft that stops in the middle takes its connection with it: the server would read the next command as
    /// part of the draft.
    @Test func anInterruptedDraftEndsTheConnection() async throws {
        struct Gone: Error {}
        let draft = try ChangeTests.draft()
        let start = Array(draft.bytes.prefix(20))
        let first = SessionTests.login + [
            .expectTagged(#"LIST "" "*""#), .send(#"* LIST (\Drafts) "/" Notes"#), .reply("OK"),
            .expectTagged(#"APPEND "Notes" (\Draft \Seen) {\#(draft.bytes.count)}"#), .send("+ go"), .expectBytes(Array(start.dropLast())),
            // Shows the client that the server has the bytes.
            .wait(.seconds(1)), .expectEnd,
        ]
        let clock = ManualClock()
        try await MailboxTests.run([first, SessionTests.login + Self.examine + Self.search], clock: clock) { mailbox, connector in
            let result = try await mailbox.change { changer in
                var isFirst = true
                return await changer.saveDraft(draft.message) {
                    guard isFirst else {
                        try await clock.waitForSleeper(within: .seconds(1))
                        clock.advance(by: .seconds(1))
                        throw Gone()
                    }
                    isFirst = false
                    return ByteBuffer(bytes: start)
                }
            }
            #expect(ChangeTests.reason(result) == .draftUnavailable)
            try await Self.search(mailbox)
            #expect(connector.count == 2)
        }
    }

    /// Stopping a change halfway would only make it uncertain.
    @Test func aCancelledCallerStillGetsTheResult() async throws {
        let (isRunning, signal) = AsyncStream.makeStream(of: Void.self)
        let (isCancelled, goOn) = AsyncStream.makeStream(of: Void.self)
        try await MailboxTests.run([SessionTests.login + Self.select + Self.look + Self.stored]) { mailbox, connector in
            let request = Task {
                try await mailbox.change { changer in
                    signal.finish()
                    for await _ in isCancelled {}
                    return await changer.setFlag(.seen, true, on: Self.message)
                }
            }
            for await _ in isRunning {}
            request.cancel()
            goOn.finish()
            let result = try await request.value
            #expect(result == .done(Self.message))
            #expect(connector.count == 1)
        }
    }

    /// A server that never answers: the change is uncertain once its longer time is over.
    @Test func aSilentServerLeavesItUncertain() async throws {
        let clock = ManualClock()
        let script = SessionTests.login + Self.select + Self.look + [Self.store, .expectEnd]
        try await MailboxTests.run([script], clock: clock) { mailbox, connector in
            async let change = Self.setSeen(mailbox)
            // The login, the folder, the message and the change were sent. The time for the change began before
            // it was sent, so the clock can move now.
            while connector.connections[0].counts.sends < 4 { try await pause() }
            clock.advance(by: .seconds(301))
            let result = try await change
            #expect(ChangeTests.doubt(result) == .interrupted(.timedOut))
        }
    }
}

private final class Counter: Sendable {
    private let value = Atomic(0)
    var count: Int { value.load(ordering: .relaxed) }
    func add() { value.add(1, ordering: .relaxed) }
}
