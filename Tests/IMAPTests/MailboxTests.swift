import HTTPCore
import HTTPTestSupport
import IMAP
import MailTestSupport
import Synchronization
import Testing

/// Gives out connections to scripted servers, one after the other.
final class ScriptedConnector: MailConnector {
    struct NoServer: Error {}

    let connections: [TestConnection]
    private let next = Mutex(0)
    /// Connections opened so far, counting failed ones.
    var count: Int { next.withLock { $0 } }

    init(_ count: Int) { connections = (0..<count).map { _ in TestConnection() } }

    func connect() async throws -> TestConnection.Client {
        let index = next.withLock { next in
            defer { next += 1 }
            return next
        }
        guard index < connections.count else { throw NoServer() }
        return connections[index].client
    }
}

@Suite(.timeLimit(.minutes(1))) struct MailboxTests {
    typealias Step = ScriptedServer.Step
    typealias TestMailbox = Mailbox<ScriptedConnector, ManualClock>

    static let noop: [Step] = [.expectTagged("NOOP"), .reply("OK")]

    /// Runs a mailbox against `scripts`, one for each connection.
    static func run(
        _ scripts: [[Step]], clock: ManualClock = ManualClock(), _ body: (TestMailbox, ScriptedConnector) async throws -> Void
    ) async throws {
        let connector = ScriptedConnector(scripts.count)
        let mailbox = TestMailbox(connector: connector, clock: clock) { SessionTests.credentials }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (script, connection) in zip(scripts, connector.connections) {
                group.addTask { try await ScriptedServer.serve(script, on: connection.server, clock: clock) }
            }
            let running = Task { await mailbox.run() }
            defer { running.cancel() }
            try await body(mailbox, connector)
            running.cancel()
            await running.value
            for connection in connector.connections { await connection.client.close(.abort) }
            try await group.waitForAll()
        }
    }

    private static func noop(_ mailbox: TestMailbox) async throws { _ = try await mailbox.use { try await $0.perform(.noop) } }

    @Test func aConnectionIsReused() async throws {
        try await Self.run([SessionTests.login + Self.noop + Self.noop]) { mailbox, connector in
            #expect(connector.count == 0)
            try await Self.noop(mailbox)
            try await Self.noop(mailbox)
            #expect(connector.count == 1)
        }
    }

    /// No connection is held when nobody asks for anything.
    @Test func anUnusedConnectionIsClosed() async throws {
        let clock = ManualClock()
        let first = SessionTests.login + Self.noop + [.expectTagged("LOGOUT"), .send("* BYE"), .reply("OK"), .expectEnd]
        try await Self.run([first, SessionTests.login + Self.noop], clock: clock) { mailbox, connector in
            try await Self.noop(mailbox)
            // Once only, when the idle timer runs: a clock that goes on would time out the logout.
            while !clock.requestedSleeps.contains(.init(offset: .seconds(300))) { await Task.yield() }
            #expect(!connector.connections[0].client.base.base.isClosed)
            clock.advance(by: .seconds(300))
            while !connector.connections[0].client.base.base.isClosed { await Task.yield() }
            while clock.sleeperCount > 0 { await Task.yield() }
            try await Self.noop(mailbox)
            #expect(connector.count == 2)
        }
    }

    @Test(arguments: [[Step.drop], [.close], [.send("* BYE idle too long"), .expectEnd]])
    func aBrokenConnectionIsReplacedOnce(_ ending: [Step]) async throws {
        let broken = SessionTests.login + [.expectTagged("NOOP")] + ending
        try await Self.run([broken, SessionTests.login + Self.noop]) { mailbox, connector in
            try await Self.noop(mailbox)
            #expect(connector.count == 2)
        }
        try await Self.run([broken, broken]) { mailbox, connector in
            await #expect(throws: SessionError.self) { try await Self.noop(mailbox) }
            #expect(connector.count == 2)
        }
        try await Self.run([broken]) { mailbox, connector in
            await #expect(throws: SessionError.self) { _ = try await mailbox.use(canRepeat: false) { try await $0.perform(.noop) } }
            #expect(connector.count == 1)
        }
    }

    /// Servers lock accounts that try a wrong password too often.
    @Test func aRefusedLoginWaitsLongerEachTime() async throws {
        let refused: [Step] = SessionTests.login.dropLast() + [.reply("NO [AUTHENTICATIONFAILED] wrong"), .expectEnd]
        let clock = ManualClock()
        try await Self.run([refused, refused, SessionTests.login + Self.noop], clock: clock) { mailbox, connector in
            await #expect(throws: MailboxError.loginFailed(serverText: "wrong")) { try await Self.noop(mailbox) }
            await #expect(throws: MailboxError.waiting(.seconds(60))) { try await Self.noop(mailbox) }
            clock.advance(by: .seconds(60))
            await #expect(throws: MailboxError.loginFailed(serverText: "wrong")) { try await Self.noop(mailbox) }
            clock.advance(by: .seconds(60))
            await #expect(throws: MailboxError.waiting(.seconds(60))) { try await Self.noop(mailbox) }
            #expect(connector.count == 2)
            clock.advance(by: .seconds(60))
            try await Self.noop(mailbox)
        }
    }

    @Test func aFailedConnectionWaits() async throws {
        let clock = ManualClock()
        try await Self.run([], clock: clock) { mailbox, connector in
            await #expect(throws: MailboxError.cannotConnect) { try await Self.noop(mailbox) }
            await #expect(throws: MailboxError.waiting(.seconds(5))) { try await Self.noop(mailbox) }
            #expect(connector.count == 1)
        }
    }

    /// A refused request leaves the connection as it was.
    @Test func anErrorInTheWorkKeepsTheConnection() async throws {
        struct Stop: Error {}
        try await Self.run([SessionTests.login + Self.noop]) { mailbox, connector in
            await #expect(throws: Stop.self) { try await mailbox.use { _ in throw Stop() } }
            try await Self.noop(mailbox)
            #expect(connector.count == 1)
        }
    }

    @Test func aCancelledRequestEndsAtOnce() async throws {
        try await Self.run([SessionTests.login + [.expectTagged("NOOP"), .send("* 1 EXISTS"), .expectEnd], SessionTests.login + Self.noop]) { mailbox, connector in
            let request = Task { try await Self.noop(mailbox) }
            // Greeting, login, and the line after the command, which shows that the server has it.
            while connector.connections[0].counts.receives < 3 { await Task.yield() }
            request.cancel()
            await #expect(throws: CancellationError.self) { try await request.value }
            try await Self.noop(mailbox)
            #expect(connector.count == 2)
        }
    }

    /// Each request that is given up costs a connection, and servers lock accounts that log in too often.
    @Test func newConnectionsAreLimited() async throws {
        let clock = ManualClock()
        let limit = 30
        let givenUp: [Step] = SessionTests.login + [.expectTagged("NOOP"), .send("* 1 EXISTS"), .expectEnd]
        let scripts = Array(repeating: givenUp, count: limit) + [SessionTests.login + Self.noop]
        try await Self.run(scripts, clock: clock) { mailbox, connector in
            for index in 0..<limit {
                let request = Task { try await Self.noop(mailbox) }
                while connector.connections[index].counts.receives < 3 { await Task.yield() }
                request.cancel()
                await #expect(throws: CancellationError.self) { try await request.value }
            }
            await #expect(throws: MailboxError.waiting(.seconds(300))) { try await Self.noop(mailbox) }
            #expect(connector.count == limit)
            clock.advance(by: .seconds(300))
            try await Self.noop(mailbox)
            #expect(connector.count == limit + 1)
        }
    }

    @Test func requestsAfterTheEndAreRefused() async throws {
        let mailbox = TestMailbox(connector: ScriptedConnector(0), clock: ManualClock()) { SessionTests.credentials }
        let running = Task { await mailbox.run() }
        running.cancel()
        await running.value
        await #expect(throws: MailboxError.busy) { try await Self.noop(mailbox) }
    }
}
