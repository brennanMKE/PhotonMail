import AuditLog
import HTTPCore
import MailCore
@testable import Outbox
import Policy
import Synchronization
import Testing

/// What each token may do now. A test changes it at any moment.
final class Authorities: Sendable {
    private let list = Mutex<[String: SendAuthority]>([:])

    subscript(token: String) -> SendAuthority? {
        get { list.withLock { $0[token] } }
        set { list.withLock { $0[token] = newValue } }
    }
}

/// An audit log in memory. It can fail, and can do something else while a record is being written.
final class TestRecorder: Sendable {
    private struct State {
        var records: [AuditRecord] = []
        var callCount = 0
        var failingCalls: Set<Int> = []
        var fails = false
        var meanwhile: (@Sendable (AuditRecord) async -> Void)?
    }

    private let state = Mutex(State())

    var records: [AuditRecord] { state.withLock { $0.records } }
    /// Such as `send allowed`.
    var steps: [String] { records.map { "\($0.action.shortName) \($0.result.shortName)" } }

    func fail(_ fails: Bool = true) { state.withLock { $0.fails = fails } }
    /// `number` calls from now, one fails.
    func fail(inCalls number: Int) { state.withLock { _ = $0.failingCalls.insert($0.callCount + number) } }
    func meanwhile(_ body: (@Sendable (AuditRecord) async -> Void)?) { state.withLock { $0.meanwhile = body } }

    func write(_ record: AuditRecord) async throws(AuditLogError) {
        let (fails, meanwhile) = state.withLock { state in
            state.callCount += 1
            return (state.fails || state.failingCalls.contains(state.callCount), state.meanwhile)
        }
        if let meanwhile { await meanwhile(record) }
        if fails { throw .notAccepted }
        state.withLock { $0.records.append(record) }
    }
}

extension AuditRecord.Action {
    var shortName: String {
        switch self {
        case .submit: "submit"
        case .approve: "approve"
        case .reject: "reject"
        case .cancel: "cancel"
        case .expire: "expire"
        case .drop: "drop"
        case .send: "send"
        default: "other"
        }
    }

    var people: [EmailAddress] {
        switch self {
        case .submit(let people), .approve(let people), .reject(let people), .cancel(let people), .expire(let people), .drop(let people),
             .send(let people): people
        default: []
        }
    }
}

extension AuditRecord.Result {
    var shortName: String {
        switch self {
        case .allowed: "allowed"
        case .refused: "refused"
        case .done: "done"
        case .failed: "failed"
        case .unknown: "unknown"
        }
    }
}

/// What the submitter of a message was told.
final class Reports: Sendable {
    private let reports = Mutex<[Progress]>([])
    var list: [Progress] { reports.withLock { $0 } }
    func add(_ progress: Progress) { reports.withLock { $0.append(progress) } }
}

/// What reached the server for good: messages with their final dot.
final class Wire: Sendable {
    struct Sent: Sendable {
        let recipients: [String]
        let bytes: ByteBuffer
        var text: String { bytes.readableView.string(in: bytes) }
    }

    private let list = Mutex<[Sent]>([])
    var sent: [Sent] { list.withLock { $0 } }
    func add(_ message: Sent) { list.withLock { $0.append(message) } }
}

/// Plays the part of `SMTP`, without a connection.
final class FakeSender: MessageSender {
    let wire: Wire
    let delivery: Delivery
    /// Just before it asks whether the message may still go.
    var beforeDot: () async -> Void = {}
    /// The server has the message, and nobody knows yet.
    var afterDot: () async -> Void = {}
    var atQuit: () async -> Void = {}
    /// The program ended before the dot, so it can't send it.
    var hasCrashed: () -> Bool = { false }
    private(set) var callCount = 0

    init(_ wire: Wire, _ delivery: Delivery = .sent) {
        self.wire = wire
        self.delivery = delivery
    }

    nonisolated(nonsending) func send(_ message: borrowing ApprovedMessage) async -> Delivery {
        callCount += 1
        guard let content = message.take() else { return .unknown }
        let isGone = message.take() == nil
        #expect(isGone)
        await beforeDot()
        if hasCrashed() { return .unknown }
        guard message.maySend else { return .notSent(.heldBack) }
        if case .notSent = delivery { return delivery }
        wire.add(.init(recipients: content.recipients.map(\.description), bytes: content.bytes))
        await afterDot()
        return delivery
    }

    nonisolated(nonsending) func quit() async { await atQuit() }
}

func makeRole(
    _ approval: SendLimits.Approval = .always, to people: [String]? = nil, repliesOnly: Bool = false, account: String = "work",
    limits: Limits = Limits()
) throws -> Role {
    let recipients: SendLimits.Recipients = if let people { .only(try people.map { try AddressRule.address($0) }) } else { .anyone }
    return try Role(
        name: "support", account: try AccountName(account), actions: [.headers, .send], folders: .any, people: .anyone, age: .any,
        sending: try SendLimits(
            recipients: recipients, repliesOnly: repliesOnly, approval: approval, recipientsPerMessage: limits.message,
            recipientsPerHour: limits.hour, recipientsPerDay: limits.day))
}

func makeAuthority(_ role: Role, account: Int = 100) throws -> SendAuthority {
    SendAuthority(role: role, accountLimit: try #require(AccountLimit(recipientsPerDay: account)))
}

func makeSubmitter(_ agent: String = "support", account: String = "work") throws -> Submitter {
    Submitter(agent: try .init(agent), tokenID: agent, account: try AccountName(account))
}

func mailbox(_ address: String, name: String? = nil) throws -> OutgoingMailbox { try OutgoingMailbox(name: name, address: address) }

func makeStamp(_ number: Int) throws -> MessageStamp {
    try MessageStamp(secondsSinceEpoch: 1_798_000_000, messageID: MessageID("<\(number)@example.com>"), boundary: "=_b\(number)")
}

/// The same number gives the same bytes. Only for values that are known to be valid.
func makeSubmission(
    _ number: Int = 1, to: [String] = ["bob@example.com"], cc: [String] = [], bcc: [String] = [], text: String = "Hello",
    from agent: String = "support", composition: Composition = .new,
    operation: SubmittedOperation = makeOperation(), stamp: Int? = nil, report: @escaping @Sendable (Progress) -> Void = { _ in }
) -> Submission {
    Submission(
        submitter: try! makeSubmitter(agent),
        message: OutgoingMessage(
            from: try! mailbox("ann@example.com", name: "Ann"), to: to.map { try! mailbox($0) }, cc: cc.map { try! mailbox($0) },
            bcc: bcc.map { try! mailbox($0) }, subject: "Message \(number)", text: text),
        composition: composition, stamp: try! makeStamp(stamp ?? number), operation: operation, report: report)
}

/// An outbox with a real ledger on a test disk, and everything else in memory. The agent `support` has a
/// role that needs approval.
final class OutboxWorld: Sendable {
    let folder: TestFolder
    let disk: TestDisk
    let clock = TestClock()
    let recorder = TestRecorder()
    let authorities = Authorities()
    let wire = Wire()

    init() throws {
        folder = try TestFolder()
        disk = TestDisk(folder)
        let program = Program(folder, disk, clock)
        try program.file.create()
        authorities["support"] = try makeAuthority(try makeRole())
    }

    /// One run of the program: a ledger and an outbox that start now, and end when `body` does.
    nonisolated(nonsending) func run<T: Sendable>(
        _ settings: MessageOutbox.Settings = .init(), _ body: nonisolated(nonsending) (MessageOutbox, SendLedger) async throws -> T
    ) async throws -> T {
        let ledger = SendLedger(folder: folder.path, calls: disk, clock: clock.clock)
        let outbox = MessageOutbox(
            ledger: ledger, settings: settings, clock: clock.clock,
            write: { [recorder] (record) async throws(AuditLogError) in try await recorder.write(record) },
            authorize: { [authorities] in authorities[$0.tokenID] })
        // Leaving the scope cancels the ledger's task and waits for it.
        async let _ = ledger.run()
        return try await body(outbox, ledger)
    }

    func sender(_ delivery: Delivery = .sent) -> FakeSender { FakeSender(wire, delivery) }
}

/// The calls of the outbox with their refusal as a result, or `nil` if there is none.
extension MessageOutbox {
    func refusalOfSubmitting(_ submission: Submission) async -> OutboxRefusal? {
        do throws(OutboxRefusal) { _ = try await submit(submission) } catch { return error }
        return nil
    }

    nonisolated(nonsending) func refusalOfSending(_ id: OutboxID, _ sender: FakeSender) async -> OutboxRefusal? {
        do throws(OutboxRefusal) { _ = try await send(id, through: sender) } catch { return error }
        return nil
    }

    /// Plays the owner, as nothing in the program can.
    func refusalOfApproving(_ id: OutboxID, _ digest: MessageDigest) async -> OutboxRefusal? {
        do throws(OutboxRefusal) { try await approve(OwnerProof(id: id, digest: digest)) } catch { return error }
        return nil
    }

    func approveAsOwner(_ id: OutboxID) async throws(OutboxRefusal) {
        guard let item = items().first(where: { $0.id == id }) else { throw .notFound }
        try await approve(OwnerProof(id: id, digest: item.digest))
    }

    func submitAndApprove(_ submission: Submission) async throws(OutboxRefusal) -> OutboxID {
        let id = try await submit(submission).id
        try await approveAsOwner(id)
        return id
    }
}

extension OwnerProof {
    static var person: AuditRecord.Person { try! AuditRecord.Person(name: "Ann", issuer: "https://id.example.com", subject: "ann-1") }
    init(id: OutboxID, digest: MessageDigest) { self.init(id: id, digest: digest, person: Self.person) }
}
