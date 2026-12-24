import HTTPCore

/// How much the hand-off holds, for each account.
package struct HandOffLimits: Sendable {
    /// Commands accepted but not started. One with a stream of its own counts until its stream is gone too,
    /// because that holds the result.
    package var places = 64
    /// The same for one agent. Must be less than `places`, so one agent can't take them all.
    package var placesPerAgent = 8
    package var commandBytes = 256 * 1024
    package var keyBytes = 256
    package var replyBytes = 1024 * 1024
    /// Finished results kept for one agent, by number and by size with their commands.
    package var resultsPerAgent = 64
    package var resultBytesPerAgent = 8 * 1024 * 1024
    /// How long a result is kept, and with it the key that would return it.
    package var resultLifetime = Duration.seconds(15 * 60)
    package var streamsPerAgent = 4
    package var eventsPerStream = 32

    package init() {}

    fileprivate func check() {
        precondition(placesPerAgent > 0 && placesPerAgent < places, "one agent must not take every place")
        precondition(commandBytes >= 0 && keyBytes > 0 && replyBytes >= 0 && resultLifetime > .zero)
        precondition(resultsPerAgent > 0 && streamsPerAgent > 0 && eventsPerStream > 0)
        precondition(resultBytesPerAgent >= commandBytes + replyBytes, "the largest result must fit")
    }
}

/// Why a request wasn't accepted. Nothing was done.
package enum HandOffRefusal: Error, Hashable, Sendable {
    /// The account's queue is full.
    case full
    /// The agent has as many waiting commands as it may.
    case agentLimit
    /// The mail system hasn't started, is shutting down or has ended.
    case closed
    case unknownAccount
    case commandTooLarge
    /// The key is empty or too long.
    case invalidKey
}

/// Passes commands from HTTP requests to the mail system, and results back as events.
///
/// Requests call ``submit(_:key:from:to:)``, ``follow(_:key:from:to:)``, ``openStream(for:on:)`` and
/// ``result(of:for:in:)``. None of them suspends. They share two things, each behind a short lock: the
/// account's queue and its ``ResultStore``. ``run()`` belongs to the server component.
package struct MailHandOff<Worker: MailWorker, C: Clock>: Sendable where C.Duration == Duration {
    package typealias Command = Worker.Command
    package typealias Reply = Worker.Reply

    /// Never changes, so finding an account takes no lock.
    let accounts: [AccountID: Account<Worker, C>]
    private let secret: OperationSecret
    private let limits: HandOffLimits

    /// - Parameters:
    ///   - isTokenValid: Checks the token again just before a command starts or a stream
    ///     opens, and for open streams after ``recheckStreams()``. It must end soon when cancelled.
    ///   - hasAccount: Whether the agent has a role for the account. Asked for streams at the same times.
    ///     Whether a command is allowed is the worker's decision.
    package init(
        workers: [AccountID: Worker], secret: OperationSecret, limits: HandOffLimits = HandOffLimits(), clock: C,
        isTokenValid: @escaping @Sendable (Agent) async -> Bool,
        hasAccount: @escaping @Sendable (AgentID, AccountID) -> Bool = { _, _ in true }
    ) {
        limits.check()
        accounts = Dictionary(uniqueKeysWithValues: workers.map { id, worker in
            (id, Account(worker: worker, limits: limits, clock: clock, isTokenValid: isTokenValid) { hasAccount($0, id) })
        })
        self.secret = secret
        self.limits = limits
    }

    /// Accepts a command, which is not the same as carrying it out: its outcome comes as an event.
    ///
    /// With a `key`, repeating the command returns the same ID and doesn't run it again while its
    /// result is kept. Without one, every call is a new command.
    package func submit(
        _ command: Command, key: String? = nil, from agent: Agent, to account: AccountID
    ) throws(HandOffRefusal) -> OperationID {
        guard let target = accounts[account] else { throw .unknownAccount }
        guard command.byteCount <= limits.commandBytes else { throw .commandTooLarge }
        let id = try operationID(key: key, agent, account)
        try target.add(.perform(Operation(id: id, agent: agent, command: command)), for: agent.id)
        return id
    }

    private func operationID(key: String?, _ agent: Agent, _ account: AccountID) throws(HandOffRefusal) -> OperationID {
        guard let key else { return .random() }
        guard 1...limits.keyBytes ~= key.utf8.count else { throw .invalidKey }
        return secret.operationID(agent: agent.id, key: key, account: account)
    }

    /// Accepts a command and returns a stream that carries its outcome and then ends.
    ///
    /// The outcome of a read goes to that stream only. When the stream is left, a read is stopped, whatever
    /// other streams the agent has. The first event can also be ``MailEvent/refused(_:)``, if the token was
    /// revoked.
    ///
    /// A change goes on without its stream, and its outcome is kept and goes to the agent's other streams
    /// too. If the mail system stops during a change, the stream ends without an event.
    ///
    /// - Parameter key: as in ``submit(_:key:from:to:)``, but only for a change. Following a change again with
    ///   its key gives its outcome, which is how a client that lost its stream finds it. For another command
    ///   the event is ``MailEvent/keyReused(_:)``.
    package func follow(
        _ command: Command, key: String? = nil, from agent: Agent, to account: AccountID
    ) throws(HandOffRefusal) -> MailEventStream<Reply> {
        guard let target = accounts[account] else { throw .unknownAccount }
        guard command.byteCount <= limits.commandBytes else { throw .commandTooLarge }
        let id = try operationID(key: command.isRead ? nil : key, agent, account)
        let subscriber = Subscriber<Reply>(agent: agent, buffer: 1)
        let place = SharedPlace { [store = target.store] in store.releasePlace(of: agent.id) }
        try target.add(.follow(Operation(id: id, agent: agent, command: command, place: place), subscriber), for: agent.id)
        return MailEventStream(subscriber) { place.leave() }
    }

    /// Asks for a stream of the agent's events on one account. Its first event says whether it is
    /// open.
    package func openStream(for agent: Agent, on account: AccountID) throws(HandOffRefusal) -> MailEventStream<Reply> {
        guard let target = accounts[account] else { throw .unknownAccount }
        let subscriber = Subscriber<Reply>(agent: agent, buffer: limits.eventsPerStream)
        try target.add(.subscribe(subscriber), for: agent.id)
        return MailEventStream(subscriber)
    }

    /// The outcome of a finished command.
    ///
    /// `nil` means any of: no such operation, not finished, no longer kept, or another agent's.
    /// The caller can't tell which, and must not say more to the agent.
    package func result(of id: OperationID, for agent: Agent, in account: AccountID) -> MailOutcome<Reply>? {
        accounts[account]?.outcome(of: id, for: agent.id)
    }

    /// Whether every account accepts commands: the mail system has started and hasn't ended.
    package var isOpen: Bool { accounts.values.allSatisfy { $0.store.isOpen } }

    /// Ends the open streams whose token is no longer valid, or whose agent has no role for the account any
    /// more. Call it after a token was revoked or roles have changed.
    ///
    /// Returns at once. Waiting commands need no call: their token is checked before they start.
    package func recheckStreams() {
        for account in accounts.values { account.recheckStreams() }
    }

    /// Sends `news` to the open streams of one agent, and to nobody else. It gets lost if there are none, or if
    /// very much of it waits, so the agent must be able to ask for the same thing.
    ///
    /// Returns at once. Only for the mail system, not for requests.
    package func tell(_ news: Reply, to agent: AgentID, in account: AccountID) {
        accounts[account]?.tell(news, to: agent)
    }

    /// The same, but only to streams with the agent's token, and it waits for room instead of losing `news`.
    package func tell(_ news: Reply, to agent: Agent, in account: AccountID) async {
        await accounts[account]?.tell(news, to: agent)
    }

    /// Does the mail work, until ``shutDown()`` or cancellation. Call it once, from
    /// `ServerComponent.run`: tasks started in a handler would run on its connection's event loop.
    ///
    /// Until it starts, requests are refused as closed. When it returns, no task is left.
    package func run() async {
        await withDiscardingTaskGroup { group in
            for account in accounts.values { group.addTask { await account.run() } }
        }
    }

    /// Refuses new commands, reports those that haven't started as not done, and ends all streams.
    ///
    /// Returns at once. A running read is cancelled. A running change is finished, and ``run()``
    /// returns after it. Call this when the server starts draining: cancelling ``run()`` also
    /// cancels a running change.
    package func shutDown() {
        for account in accounts.values { account.close() }
    }
}
