import Synchronization

/// One account's finished results, and how many places in its queue are taken.
///
/// Requests share this, behind one short lock. The places are counted here because the queue's own
/// lock can't cover them, and a third lock isn't approved (docs/PLAN.md section 3).
final class ResultStore<Command: MailCommand, Reply: MailReply, Instant: InstantProtocol>: Sendable
where Instant: Sendable {
    typealias Outcome = MailOutcome<Reply>

    struct Entry: Sendable {
        let agent: AgentID
        let command: Command
        let outcome: Outcome
        let expires: Instant
        let byteCount: Int
    }

    private struct AgentRecord {
        /// Places taken by commands that haven't started.
        var places = 0
        /// Its results, oldest first.
        var results: [OperationID] = []
        var byteCount = 0
        var isEmpty: Bool { places == 0 && results.isEmpty }
    }

    private enum Phase { case notStarted, open, closed }

    private struct State {
        var phase = Phase.notStarted
        var places = 0
        var agents: [AgentID: AgentRecord] = [:]
        var entries: [OperationID: Entry] = [:]

        mutating func remove(_ id: OperationID) -> Entry? {
            guard let entry = entries.removeValue(forKey: id) else { return nil }
            agents[entry.agent]?.results.removeAll { $0 == id }
            agents[entry.agent]?.byteCount -= entry.byteCount
            if agents[entry.agent]?.isEmpty == true { agents[entry.agent] = nil }
            return entry
        }
    }

    private let limits: HandOffLimits
    private let state = Mutex(State())

    init(limits: HandOffLimits) { self.limits = limits }

    // MARK: Called by requests

    func takePlace(for agent: AgentID) throws(HandOffRefusal) {
        let refusal: HandOffRefusal? = state.withLock { state in
            guard state.phase == .open else { return .closed }
            guard state.places < limits.places else { return .full }
            guard state.agents[agent]?.places ?? 0 < limits.placesPerAgent else { return .agentLimit }
            state.places += 1
            state.agents[agent, default: AgentRecord()].places += 1
            return nil
        }
        if let refusal { throw refusal }
    }

    func outcome(of id: OperationID, for agent: AgentID, now: Instant) -> Outcome? {
        guard let entry = entry(id, now: now), entry.agent == agent else { return nil }
        return entry.outcome
    }

    // MARK: Called by both

    func releasePlace(of agent: AgentID) {
        state.withLock { state in
            state.places -= 1
            state.agents[agent]?.places -= 1
            if state.agents[agent]?.isEmpty == true { state.agents[agent] = nil }
        }
    }

    func entry(_ id: OperationID, now: Instant) -> Entry? {
        state.withLock { state in state.entries[id].flatMap { now < $0.expires ? $0 : nil } }
    }

    // MARK: Called by the account's task

    var isOpen: Bool { state.withLock { $0.phase == .open } }

    /// Lets commands in. Returns `false` if that happened before, or it was closed first.
    func open() -> Bool {
        state.withLock { state in
            guard state.phase == .notStarted else { return false }
            state.phase = .open
            return true
        }
    }

    func close() { state.withLock { $0.phase = .closed } }

    /// Keeps a result, replacing an earlier one with the same ID. If the agent then has too much,
    /// its oldest reads go first: forgetting a change means that its key would run it again.
    func keep(_ outcome: Outcome, of command: Command, as id: OperationID, for agent: AgentID, until expires: Instant) {
        let size = command.byteCount + outcome.byteCount
        let entry = Entry(agent: agent, command: command, outcome: outcome, expires: expires, byteCount: size)
        // Handed out of the lock, so large values are freed after it.
        let removed = state.withLock { state in
            var removed = [state.remove(id)]
            state.entries[id] = entry
            var record = state.agents[agent, default: AgentRecord()]
            record.results.append(id)
            record.byteCount += size
            state.agents[agent] = record
            while let record = state.agents[agent], record.results.count > 1,
                record.results.count > limits.resultsPerAgent || record.byteCount > limits.resultBytesPerAgent {
                let older = record.results.dropLast()
                let oldestRead = older.first { state.entries[$0]?.command.isRead == true }
                removed.append(state.remove(oldestRead ?? record.results[0]))
            }
            return removed
        }
        _ = removed
    }

    /// Forgets results whose time is up, and returns whether any are left.
    func removeExpired(now: Instant) -> Bool {
        let (hasMore, removed) = state.withLock { state in
            let expired = state.entries.filter { $0.value.expires <= now }
            for id in expired.keys { _ = state.remove(id) }
            return (!state.entries.isEmpty, expired)
        }
        _ = removed
        return hasMore
    }

    /// For tests: everything that takes memory.
    var counts: (places: Int, agents: Int, results: Int) {
        state.withLock { ($0.places, $0.agents.count, $0.entries.count) }
    }
}
