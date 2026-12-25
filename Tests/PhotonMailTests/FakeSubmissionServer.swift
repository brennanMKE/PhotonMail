import HTTPCore
import HTTPTestSupport
import IMAP
import MailCore
import MailTestSupport
import MailTransport
@testable import Outbox
import Policy
import Synchronization
@testable import PhotonMail

/// An SMTP server in memory, which also opens the connections to it.
final class FakeSubmissionServer: MailConnector {
    enum Connecting: Sendable { case works, fails, hangs }
    enum Fault: Sendable {
        case refusesLogin
        case refusesRecipients
        /// Waits for ``release()`` before it asks for the message.
        case holdsData
        /// Has the message, and answers after ``release()``.
        case holdsAnswer
        /// Has the message, and ends the connection instead of saying so.
        case dropsAnswer
    }
    struct Sent: Sendable {
        let recipients: [String]
        let text: String
    }

    private struct State {
        var connecting = Connecting.works
        var fault: Fault?
        var attempts = 0
        var sent: [Sent] = []
        var logins: [String] = []
        var isHolding = false
        var open = 0
    }

    private let state = Mutex(State())
    private let accepted = BoundedAsyncQueue<TestConnection>(capacity: 100)
    private let gate = BoundedAsyncQueue<Void>(capacity: 10)

    var attempts: Int { state.withLock { $0.attempts } }
    /// Whether a connection is open. Time that passes then can end it in the middle.
    var isBusy: Bool { state.withLock { $0.open > 0 } }
    /// Every message that got here with its final dot.
    var sent: [Sent] { state.withLock { $0.sent } }
    /// Each login, in base64 as it came.
    var logins: [String] { state.withLock { $0.logins } }
    func set(_ connecting: Connecting) { state.withLock { $0.connecting = connecting } }
    func set(_ fault: Fault?) { state.withLock { $0.fault = fault } }
    func release() { _ = gate.trySend(()) }
    func waitUntilHolding() async throws { while !state.withLock({ $0.isHolding }) { try await pause() } }
    func waitForAttempts(_ count: Int) async throws { while attempts < count { try await pause() } }
    func stop() { accepted.finish() }

    func connect() async throws -> TestConnection.Client {
        let connecting = state.withLock { state in
            state.attempts += 1
            return state.connecting
        }
        switch connecting {
        case .works: break
        case .fails: throw TransportError.connectionReset
        case .hangs: _ = await BoundedAsyncQueue<Void>(capacity: 1).next()
        }
        let connection = TestConnection()
        state.withLock { $0.open += 1 }
        _ = accepted.trySend(connection)
        return connection.client
    }

    func run() async {
        await withDiscardingTaskGroup { group in
            while let connection = await accepted.next() {
                group.addTask {
                    try? await self.serve(connection.server)
                    await connection.server.close(.normal)
                    self.state.withLock { $0.open -= 1 }
                }
            }
        }
    }

    private func hold() async {
        state.withLock { $0.isHolding = true }
        _ = await gate.next()
        state.withLock { $0.isHolding = false }
    }

    private func serve(_ transport: InMemoryTransport) async throws {
        var buffer = ByteBuffer()
        func line() async throws -> String? {
            while true {
                let text = Array(buffer.readableView.string(in: buffer).utf8)
                if let end = text.firstRange(of: [13, 10]) {
                    buffer.moveReaderIndex(forwardBy: end.upperBound)
                    return String(decoding: text[..<end.lowerBound], as: UTF8.self)
                }
                if try await transport.receive(into: &buffer, maxLength: 65_536) == 0 { return nil }
            }
        }
        func say(_ text: String) async throws { try await transport.send(ByteBuffer(bytes: (text + "\r\n").utf8), endOfStream: false) }

        let fault = state.withLock { $0.fault }
        var recipients: [String] = []
        try await say("220 \(serverWords)")
        while let command = try await line() {
            switch command.prefix(4).uppercased() {
            case "EHLO": try await say("250-\(serverWords)\r\n250 AUTH PLAIN")
            case "AUTH":
                state.withLock { $0.logins.append(String(command.split(separator: " ").last ?? "")) }
                // It says the password again, as some server might.
                try await say(fault == .refusesLogin ? "535 \(serverWords) \(command)" : "235 in")
            case "RCPT":
                if fault == .refusesRecipients {
                    try await say("550 \(serverWords)")
                } else {
                    recipients.append(String(command.dropFirst("RCPT TO:<".count).dropLast()))
                    try await say("250 ok")
                }
            case "DATA":
                if fault == .holdsData { await hold() }
                try await say("354 go")
                var lines: [String] = []
                while let line = try await line(), line != "." { lines.append(line) }
                state.withLock { $0.sent.append(Sent(recipients: recipients, text: lines.joined(separator: "\n"))) }
                if fault == .holdsAnswer { await hold() }
                if fault == .dropsAnswer { return }
                try await say("250 \(serverWords)")
            case "QUIT":
                try await say("221 bye")
                return
            default: try await say("250 ok")
            }
        }
    }
}

/// What the accounts of a `ReadingServer` send with.
struct SendingWorld: Sendable {
    let server = FakeSubmissionServer()
    /// Milliseconds on the outbox's clock.
    private let elapsed = Elapsed()
    var limit = AccountLimit.standard
    var outbox = MessageOutbox.Settings()

    private final class Elapsed: Sendable { let value = Mutex<Int64>(0) }

    var account: SendingAccount {
        SendingAccount(connector: server, limit: limit) { try Credentials(user: "ann@example.com", password: "secret") }
    }

    var settings: SendingSettings {
        var settings = SendingSettings()
        settings.outbox = outbox
        settings.outbox.clock = LedgerClock { [elapsed] in .init(boot: [1], elapsed: elapsed.value.withLock { $0 }, wall: testNow) }
        return settings
    }

    /// For the outbox only.
    func advance(minutes: Int64) { elapsed.value.withLock { $0 += minutes * 60_000 } }
}

/// - Parameter people: needed for a role without approval.
func makeLimits(
    _ approval: SendLimits.Approval, to people: [String]? = ["bob@example.com", "carol@example.org"], repliesOnly: Bool = false,
    perMessage: Int? = nil, perDay: Int = 100
) throws -> SendLimits {
    try SendLimits(
        recipients: try people.map { .only(try $0.map { try .address($0) }) } ?? .anyone, repliesOnly: repliesOnly, approval: approval,
        recipientsPerHour: perDay, recipientsPerDay: perDay)
}
