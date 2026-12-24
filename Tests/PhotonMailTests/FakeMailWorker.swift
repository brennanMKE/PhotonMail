import HTTPCore
import MailTestSupport
import Synchronization
import Testing
@testable import PhotonMail

struct FakeCommand: MailCommand {
    var text: String
    var isRead = false
    /// Waits for ``FakeWorker/release()`` or cancellation.
    var stalls = false
    var byteCount = 1

    static func read(_ text: String, stalls: Bool = false) -> Self { Self(text: text, isRead: true, stalls: stalls) }
    static func change(_ text: String, stalls: Bool = false) -> Self { Self(text: text, stalls: stalls) }
}

struct FakeReply: MailReply, Equatable {
    var text: String
    var byteCount = 1
}

/// Answers "x" with "did x". "refuse", "fail", "uncertain" and "not done" throw, and "large" gives a reply over any limit.
final class FakeWorker: MailWorker {
    private let log = Mutex<(started: [String], cancelled: [String])>(([], []))
    private let starts = BoundedAsyncQueue<String>(capacity: 10_000)
    private let gate = BoundedAsyncQueue<Void>(capacity: 100)

    var started: [String] { log.withLock { $0.started } }
    var cancelled: [String] { log.withLock { $0.cancelled } }

    /// Lets one stalled command go on, now or when it stalls.
    func release() { _ = gate.trySend(()) }
    /// The next command that started.
    func nextStart() async -> String? { await starts.next() }

    func perform(_ command: FakeCommand, as id: OperationID, for agent: Agent) async throws(MailWorkError) -> FakeReply {
        log.withLock { $0.started.append(command.text) }
        _ = starts.trySend(command.text)
        if command.stalls, await gate.next() == nil {
            log.withLock { $0.cancelled.append(command.text) }
            throw .failed("cancelled")
        }
        switch command.text {
        case "refuse": throw .refused("not allowed")
        case "fail": throw .failed("lost connection")
        case "uncertain": throw .uncertain("who knows")
        case "not done": throw .notDone("no connection")
        case "large": return FakeReply(text: "", byteCount: .max)
        default: return FakeReply(text: "did \(command.text)")
        }
    }
}

typealias FakeHandOff = MailHandOff<FakeWorker, ManualClock>
typealias FakeStream = MailEventStream<FakeReply>

let work = AccountID("work")
let home = AccountID("home")
let alice = Agent(id: AgentID("alice"), tokenID: "a1")
let bob = Agent(id: AgentID("bob"), tokenID: "b1")

/// Events and outcomes as text, so tests can compare them.
func text(_ outcome: MailOutcome<FakeReply>?) -> String? {
    switch outcome {
    case nil: nil
    case .done(let reply): reply.text
    case .doneReplyTooLarge: "done, reply too large"
    case .failed(let reason): "failed: \(reason)"
    case .uncertain(let reason): "uncertain: \(reason)"
    case .notDone(let reason): "not done: \(reason)"
    }
}

extension MailEventStream<FakeReply> {
    /// The next event, which must be the end of `id`.
    func outcome(of id: OperationID, sourceLocation: SourceLocation = #_sourceLocation) async -> String? {
        guard case .finished(id, let outcome) = await next() else {
            Issue.record("expected the operation to finish", sourceLocation: sourceLocation)
            return nil
        }
        return text(outcome)
    }
}

/// A running hand-off for two accounts, on a clock that doesn't move by itself.
struct Fixture {
    let clock = ManualClock()
    let worker = FakeWorker()
    let revoked = RevokedTokens()
    let handOff: FakeHandOff

    final class RevokedTokens: Sendable {
        private let ids = Mutex<Set<String>>([])
        func insert(_ id: String) { ids.withLock { _ = $0.insert(id) } }
        func contains(_ id: String) -> Bool { ids.withLock { $0.contains(id) } }
    }

    init(limits: HandOffLimits = HandOffLimits()) throws {
        let secret = try #require(OperationSecret(Array(0..<32)))
        handOff = MailHandOff(
            workers: [work: worker, home: FakeWorker()], secret: secret, limits: limits, clock: clock,
            isTokenValid: { [revoked] in !revoked.contains($0.tokenID) })
    }

    /// Runs the mail system during `body`, then shuts it down and checks that it ends.
    static func run(limits: HandOffLimits = HandOffLimits(), _ body: (Fixture) async throws -> Void) async throws {
        let fixture = try Fixture(limits: limits)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { await fixture.handOff.run() }
            while !fixture.isOpen { await Task.yield() }
            defer { group.cancelAll() }
            try await body(fixture)
            fixture.handOff.shutDown()
            try await group.waitForAll()
        }
        #expect(fixture.places == 0)
    }

    var places: Int { handOff.accounts.values.reduce(0) { $0 + $1.store.counts.places } }

    func submit(_ command: FakeCommand, key: String? = nil, from agent: Agent = alice) throws -> OperationID {
        try handOff.submit(command, key: key, from: agent, to: work)
    }

    func result(_ id: OperationID, for agent: Agent = alice) -> String? {
        text(handOff.result(of: id, for: agent, in: work))
    }

    /// A stream that has sent its first event.
    func openStream(for agent: Agent = alice) async throws -> FakeStream {
        let stream = try handOff.openStream(for: agent, on: work)
        guard case .opened = await stream.next() else {
            Issue.record("the stream didn't open")
            return stream
        }
        return stream
    }
}
