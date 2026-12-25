import HTTPCore
package import Outbox
import Policy
import Synchronization

/// How far a message that an agent submitted has come. The agent gets the raw value.
package enum SubmissionState: String, Sendable, CaseIterable {
    case waitingForApproval = "waiting_for_approval"
    /// It goes out as soon as the mail server can be reached.
    case ready
    case sending
    case sent
    case notSent = "not_sent"
    /// It may have been sent.
    case unknown
    case expired
    case cancelled

    package var isFinal: Bool {
        switch self {
        case .waitingForApproval, .ready, .sending: false
        case .sent, .notSent, .unknown, .expired, .cancelled: true
        }
    }

    /// Why a message wasn't sent is for the owner, so an agent isn't told that the owner turned it down either.
    init(_ ending: Progress.Ending) {
        self = switch ending {
        case .sent: .sent
        case .notSent, .rejected: .notSent
        case .unknown: .unknown
        case .expired: .expired
        case .cancelled: .cancelled
        }
    }
}

/// What an agent is told about one of its submissions. It says nothing about the message itself.
package struct SubmissionReport: Sendable, Equatable {
    static let byteCount = 64

    /// The ID of the operation that submitted it.
    package let id: OperationID
    package let state: SubmissionState
    /// Seconds since 1970.
    package let submitted: Int64
    /// The agent wants it back, but it is on its way.
    package var isCancelling = false
}

package struct SubmissionList: Sendable, Equatable {
    static let limit = 100

    /// Newest first.
    package let submissions: [SubmissionReport]
    /// How many older ones there are.
    package let omitted: Int
}

/// What became of the messages that agents submitted. In memory, like the outbox. A new one starts with what the
/// ledger remembers: the messages that were sent, or may have been.
///
/// It holds no part of a message. Each entry belongs to one agent and one account, and every function that
/// answers an agent takes both.
///
/// **What is kept:** a message that was sent, or may have been, for seven days. That is as long as the ledger
/// refuses it, so a repeated command gets its first result here. There are few, because the ledger allows 500
/// recipients in a day. Of the others, only the last 100 of each agent. Forgetting one never leads to a second
/// message: the ledger decides that.
final class Submissions: Sendable {
    static let lifetime = Duration.seconds(7 * 24 * 60 * 60)
    static let unsentPerAgent = 100
    /// Endings that nobody was told yet. More than this get lost, and the agents have to ask.
    static let newsLimit = 256

    /// An accepted message that may go out now.
    struct Ready: Sendable {
        let id: OperationID
        let outboxID: OutboxID
    }

    struct News: Sendable {
        let agent: AgentID
        let account: Policy.AccountName
        let report: SubmissionReport
    }

    enum Start: Equatable {
        case new
        /// The same command came before.
        case earlier(SubmissionReport)
        /// The same key came with another message.
        case otherMessage
    }

    private struct Entry {
        let agent: AgentID
        let account: Policy.AccountName
        /// `content` of the ``SubmittedOperation``.
        let content: SIMD8<UInt32>
        let submitted: Int64
        /// Counts up.
        let number: Int
        var state = SubmissionState.waitingForApproval
        var isCancelling = false
        /// Set once the outbox has it.
        var outboxID: OutboxID?
        var ended: Duration?

        func report(_ id: OperationID) -> SubmissionReport {
            SubmissionReport(id: id, state: state, submitted: submitted, isCancelling: isCancelling && !state.isFinal)
        }
    }

    private struct State {
        var entries: [OperationID: Entry] = [:]
        var lastNumber = 0
        var news: [News] = []
    }

    /// Time since some moment. It never goes back.
    private let time: @Sendable () -> Duration
    /// Never held together with another lock.
    private let state = Mutex(State())
    /// Something has changed. One is enough for any number of changes.
    let changes = BoundedAsyncQueue<Void>(capacity: 1)

    /// - Parameter sends: from the ledger.
    init(remembering sends: [LedgerMemory.Send] = [], time: @escaping @Sendable () -> Duration) {
        self.time = time
        let now = time()
        state.withLock { state in
            for send in sends {
                guard let account = try? Policy.AccountName(send.account) else { continue }
                state.lastNumber += 1
                state.entries[OperationID(words: send.operation.id)] = Entry(
                    agent: AgentID(send.agent), account: account, content: send.operation.content, submitted: send.operation.submitted,
                    number: state.lastNumber, state: send.isCertain ? .sent : .unknown, ended: now)
            }
        }
    }

    // MARK: For the person whose account it is

    struct Ended: Sendable, Equatable {
        let agent: AgentID
        let account: Policy.AccountName
        let state: SubmissionState
        /// Seconds since 1970.
        let submitted: Int64
    }

    /// Messages of any agent that left the outbox, the newest first.
    func ended(in accounts: Set<Policy.AccountName>, limit: Int) -> [Ended] {
        state.withLock { $0.entries }.values.filter { $0.state.isFinal && accounts.contains($0.account) }
            .sorted { $0.number > $1.number }.prefix(limit)
            .map { Ended(agent: $0.agent, account: $0.account, state: $0.state, submitted: $0.submitted) }
    }

    // MARK: Called by an account's worker

    /// Call it before the outbox gets the message, and then ``accept(_:as:)`` or ``remove(_:)``.
    func start(_ operation: SubmittedOperation, of agent: AgentID, in account: Policy.AccountName) -> Start {
        let now = time()
        let id = OperationID(words: operation.id)
        return state.withLock { state in
            // As an ID is an HMAC of the agent and the account, it is never another agent's.
            state.entries = state.entries.filter { $0.value.ended.map { now - $0 < Self.lifetime } ?? true }
            if let entry = state.entries[id] {
                return entry.content == operation.content && entry.agent == agent && entry.account == account ? .earlier(entry.report(id)) : .otherMessage
            }
            state.lastNumber += 1
            state.entries[id] = Entry(agent: agent, account: account, content: operation.content, submitted: operation.submitted, number: state.lastNumber)
            return .new
        }
    }

    /// The outbox has it. It may even have been sent by now.
    func accept(_ id: OperationID, as outboxID: OutboxID) -> SubmissionReport? {
        let report = state.withLock { state in
            state.entries[id]?.outboxID = outboxID
            return state.entries[id]?.report(id)
        }
        wake()
        return report
    }

    /// The outbox refused it, so the same command may be tried again.
    func remove(_ id: OperationID) { state.withLock { $0.entries[id] = nil } }

    /// `nil` also for another agent's.
    func report(_ id: OperationID, of agent: AgentID, in account: Policy.AccountName) -> SubmissionReport? {
        state.withLock { state in
            guard let entry = state.entries[id], entry.agent == agent, entry.account == account else { return nil }
            return entry.report(id)
        }
    }

    func reports(of agent: AgentID, in account: Policy.AccountName) -> SubmissionList {
        let mine = state.withLock { $0.entries }.filter { $0.value.agent == agent && $0.value.account == account }
            .sorted { $0.value.number > $1.value.number }
        return SubmissionList(
            submissions: mine.prefix(SubmissionList.limit).map { $0.value.report($0.key) }, omitted: max(0, mine.count - SubmissionList.limit))
    }

    /// Notes that the agent wants it back, and returns where the outbox has it. `nil` if it has ended.
    func startCancelling(_ id: OperationID, of agent: AgentID, in account: Policy.AccountName) -> OutboxID? {
        state.withLock { state in
            guard let entry = state.entries[id], entry.agent == agent, entry.account == account, !entry.state.isFinal else { return nil }
            state.entries[id]?.isCancelling = true
            return entry.outboxID
        }
    }

    // MARK: Called by the outbox

    func note(_ progress: Progress, of id: OperationID) {
        let now = time()
        state.withLock { state in
            guard var entry = state.entries[id], !entry.state.isFinal else { return }
            switch progress {
            case .ready(let outboxID): (entry.state, entry.outboxID) = (.ready, outboxID)
            case .ended(let ending): (entry.state, entry.ended) = (SubmissionState(ending), now)
            }
            state.entries[id] = entry
            guard entry.state.isFinal else { return }
            if state.news.count < Self.newsLimit { state.news.append(News(agent: entry.agent, account: entry.account, report: entry.report(id))) }
            Self.forgetUnsent(of: entry.agent, in: &state)
        }
        wake()
    }

    private static func forgetUnsent(of agent: AgentID, in state: inout State) {
        let unsent = state.entries.filter { _, entry in
            entry.agent == agent && [.notSent, .expired, .cancelled].contains(entry.state)
        }
        guard unsent.count > unsentPerAgent else { return }
        for (id, _) in unsent.sorted(by: { $0.value.number < $1.value.number }).prefix(unsent.count - unsentPerAgent) { state.entries[id] = nil }
    }

    // MARK: Called by the task that sends

    /// The oldest one that may go out.
    func nextReady(in account: Policy.AccountName) -> Ready? {
        state.withLock { state in
            let ready = state.entries.filter { $0.value.state == .ready && $0.value.account == account }
            guard let (id, entry) = ready.min(by: { $0.value.number < $1.value.number }), let outboxID = entry.outboxID else { return nil }
            return Ready(id: id, outboxID: outboxID)
        }
    }

    /// Returns `false` if it can't be sent any more.
    func startSending(_ id: OperationID) -> Bool {
        state.withLock { state in
            guard state.entries[id]?.state == .ready else { return false }
            state.entries[id]?.state = .sending
            return true
        }
    }

    /// Some messages haven't ended yet.
    var isBusy: Bool { state.withLock { $0.entries.values.contains { !$0.state.isFinal } } }

    func takeNews() -> [News] {
        state.withLock { state in
            defer { state.news = [] }
            return state.news
        }
    }

    func wake() { _ = changes.trySend(()) }

    /// For tests: everything that takes memory.
    var count: Int { state.withLock { $0.entries.count } }
}
