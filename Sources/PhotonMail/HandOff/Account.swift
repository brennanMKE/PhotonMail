import HTTPCore
import Synchronization

/// An accepted command.
struct Operation<Command: MailCommand>: Sendable {
    let id: OperationID
    let agent: Agent
    let command: Command
    /// Set if it has a stream of its own.
    var place: SharedPlace?
    var isFollowed: Bool { place != nil }

    /// Its outcome goes to its stream only.
    var isPrivate: Bool { isFollowed && command.isRead }
}

/// The place of a command with a stream of its own. It is given back when the command no longer waits **and**
/// its stream is gone. A change waits on without its stream, so without the first of the two, an agent that
/// keeps leaving could queue changes without limit.
final class SharedPlace: Sendable {
    private let holders = Atomic(2)
    private let release: @Sendable () -> Void

    init(release: @escaping @Sendable () -> Void) { self.release = release }

    /// Each of the two calls it once.
    func leave() { if holders.subtract(1, ordering: .acquiringAndReleasing).newValue == 0 { release() } }
}

/// What a request puts in an account's queue.
enum AccountRequest<Command: MailCommand, Reply: MailReply>: Sendable {
    case perform(Operation<Command>)
    /// A command with a stream of its own, which carries its outcome and nothing else.
    case follow(Operation<Command>, Subscriber<Reply>)
    case subscribe(Subscriber<Reply>)
}

/// One account's queue and results, shared by requests and the task that does the work.
final class Account<Worker: MailWorker, C: Clock>: Sendable where C.Duration == Duration {
    typealias Request = AccountRequest<Worker.Command, Worker.Reply>
    typealias Outcome = MailOutcome<Worker.Reply>

    let store: ResultStore<Worker.Command, Worker.Reply, C.Instant>
    fileprivate let queue: BoundedAsyncQueue<Request>
    /// Asks the account's task to check the tokens and roles of open streams. One is enough for any number of
    /// changes. It isn't a request, because the queue may be full.
    fileprivate let tokenChanges = BoundedAsyncQueue<Void>(capacity: 1)
    /// What to tell an agent, besides the outcomes of its commands.
    fileprivate let news = BoundedAsyncQueue<News<Worker.Reply>>(capacity: 256)
    fileprivate let worker: Worker
    fileprivate let limits: HandOffLimits
    fileprivate let clock: C
    fileprivate let isTokenValid: @Sendable (Agent) async -> Bool
    private let hasRole: @Sendable (AgentID) -> Bool

    init(
        worker: Worker, limits: HandOffLimits, clock: C, isTokenValid: @escaping @Sendable (Agent) async -> Bool,
        hasRole: @escaping @Sendable (AgentID) -> Bool
    ) {
        self.worker = worker
        self.limits = limits
        self.clock = clock
        self.isTokenValid = isTokenValid
        self.hasRole = hasRole
        store = ResultStore(limits: limits)
        queue = BoundedAsyncQueue(capacity: limits.places)
    }

    // MARK: Called by requests

    /// Takes the two locks one after the other, never together.
    func add(_ request: Request, for agent: AgentID) throws(HandOffRefusal) {
        try store.takePlace(for: agent)
        // Everything in the queue has a place, and there are as many places as the queue holds. So
        // it can't be full, and `false` means that it was closed since the line above.
        guard queue.trySend(request) else {
            store.releasePlace(of: agent)
            throw .closed
        }
    }

    func outcome(of id: OperationID, for agent: AgentID) -> Outcome? {
        store.outcome(of: id, for: agent, now: clock.now)
    }

    /// The token must have been revoked, or the role taken away, before this.
    func recheckStreams() { _ = tokenChanges.trySend(()) }

    func tell(_ reply: Worker.Reply, to agent: AgentID) { _ = news.trySend(News(agent: agent, reply: reply)) }

    func tell(_ reply: Worker.Reply, to agent: Agent) async {
        try? await news.send(News(agent: agent.id, tokenID: agent.tokenID, reply: reply))
    }

    func close() {
        store.close()
        queue.finish()
    }

    // MARK: The account's task

    func run() async {
        guard store.open() else { return }
        await withTaskGroup(of: Step<Worker>.self) { group in
            var state = AccountState(account: self)
            state.start(in: &group)
            while !state.hasEnded, let step = await group.next() { state.handle(step, in: &group) }
            // What is left only waits: for time to pass, a token check or change, news, or a subscriber to leave.
            group.cancelAll()
        }
    }

    /// Why `agent` can't have a stream, or `nil` if it can.
    fileprivate func streamRefusal(for agent: Agent) async -> MailEvent<Worker.Reply>.StreamRefusal? {
        // First, because roles change after old tokens are revoked: then this never says yes to a revoked
        // token because of a role that came later.
        let hasRole = hasRole(agent.id)
        guard await isTokenValid(agent) else { return .tokenRefused }
        return hasRole ? nil : .accountRefused
    }

    fileprivate func carryOut(_ operation: Operation<Worker.Command>, unless stopped: BoundedAsyncQueue<Void>) async -> Outcome {
        guard operation.command.isRead else { return await carryOut(operation) }
        return await withTaskGroup(of: Outcome?.self) { group in
            group.addTask { await self.carryOut(operation) }
            group.addTask {
                _ = await stopped.next()
                return nil
            }
            var outcome = await group.next() ?? nil
            group.cancelAll()
            while let next = await group.next() { outcome = outcome ?? next }
            return outcome ?? .notDone(.nobodyWaiting)
        }
    }

    private func carryOut(_ operation: Operation<Worker.Command>) async -> Outcome {
        let isValid = await isTokenValid(operation.agent)
        // First, because a check that was cancelled may answer anything.
        if Task.isCancelled { return .notDone(.shuttingDown) }
        guard isValid else { return .notDone(.tokenRefused) }
        do {
            let reply = try await worker.perform(operation.command, as: operation.id, for: operation.agent)
            return reply.byteCount <= limits.replyBytes ? .done(reply) : .doneReplyTooLarge
        } catch {
            switch error {
            case .refused(let reason): return .notDone(.refused(reason))
            case .failed(let reason): return .failed(reason)
            case .notDone(let reason): return .notDone(.failed(reason))
            case .uncertain(let reason): return .uncertain(reason)
            }
        }
    }
}

fileprivate struct News<Reply: MailReply>: Sendable {
    let agent: AgentID
    /// Only for streams with this token, or `nil` for all of the agent's.
    var tokenID: String?
    let reply: Reply
}

/// Something the account's task waited for.
private enum Step<Worker: MailWorker>: Sendable {
    /// A request arrived, or `nil` if the queue is closed.
    case request(AccountRequest<Worker.Command, Worker.Reply>?)
    case finished(MailOutcome<Worker.Reply>)
    case checkedStream(Int, MailEvent<Worker.Reply>.StreamRefusal?)
    case streamEnded(Int)
    /// A token was revoked or roles have changed, or `nil` if the task was cancelled.
    case tokensChanged(Void?)
    /// `nil` if the task was cancelled.
    case news(News<Worker.Reply>?)
    case resultsExpired
}

/// Everything the account's task knows. Only that task touches it, so it needs no lock.
private struct AccountState<Worker: MailWorker, C: Clock> where C.Duration == Duration {
    typealias Command = Worker.Command
    typealias Outcome = MailOutcome<Worker.Reply>
    typealias Event = MailEvent<Worker.Reply>
    typealias Tasks = TaskGroup<Step<Worker>>

    private struct Running {
        let operation: Operation<Command>
        let stop = BoundedAsyncQueue<Void>(capacity: 1)
        /// It was stopped and its outcome reported, but the worker hasn't returned yet.
        var isAbandoned = false
    }

    private struct Stream {
        let subscriber: Subscriber<Worker.Reply>
        var isOpen = false
        /// The one command that it follows, or `nil` for a stream of all the agent's events.
        var operation: OperationID?
    }

    private let account: Account<Worker, C>
    private var store: ResultStore<Command, Worker.Reply, C.Instant> { account.store }
    /// Each holds a place, so there are at most `limits.places`.
    private var waiting: [Operation<Command>] = []
    private var running: Running?
    private var streams: [Int: Stream] = [:]
    private var lastStream = 0
    private var hasResults = false
    private var isTimerSet = false
    private var isClosing = false

    init(account: Account<Worker, C>) { self.account = account }

    var hasEnded: Bool { isClosing && running == nil }

    func start(in tasks: inout Tasks) {
        waitForRequest(in: &tasks)
        waitForTokenChange(in: &tasks)
        waitForNews(in: &tasks)
    }

    mutating func handle(_ step: Step<Worker>, in tasks: inout Tasks) {
        switch step {
        case .request(let request):
            if let request { receive(request, in: &tasks) }
            if request != nil, store.isOpen {
                waitForRequest(in: &tasks)
            } else {
                shutDown(in: &tasks)
            }
        case .finished(let outcome):
            guard let ended = running else { break }
            running = nil
            if !ended.isAbandoned { report(outcome, of: ended.operation) }
        case .checkedStream(let number, let refusal):
            guard let subscriber = streams[number]?.subscriber else { break }
            if let refusal {
                _ = subscriber.events.trySend(.refused(refusal))
                endStream(number)
            } else {
                if streams[number]?.isOpen == true { break }
                if !isListening(subscriber.agent) { account.worker.listening(true, subscriber.agent) }
                streams[number]?.isOpen = true
                _ = subscriber.events.trySend(.opened)
            }
        case .streamEnded(let number):
            endStream(number)
        case .tokensChanged(let change):
            guard change != nil else { break }
            // First, so that a change during these checks leads to new ones.
            waitForTokenChange(in: &tasks)
            account.worker.accessChanged()
            for (number, stream) in streams { check(stream.subscriber, number, in: &tasks) }
        case .news(let news):
            guard let news else { break }
            waitForNews(in: &tasks)
            send(.news(news.reply), to: news.agent, tokenID: news.tokenID)
        case .resultsExpired:
            isTimerSet = false
            hasResults = store.removeExpired(now: account.clock.now)
        }
        startNext(in: &tasks)
        if hasResults, !isTimerSet { setTimer(in: &tasks) }
    }

    private func waitForRequest(in tasks: inout Tasks) {
        tasks.addTask { [queue = account.queue] in .request(await queue.next()) }
    }

    private func waitForTokenChange(in tasks: inout Tasks) {
        tasks.addTask { [changes = account.tokenChanges] in .tokensChanged(await changes.next()) }
    }

    private func waitForNews(in tasks: inout Tasks) {
        tasks.addTask { [news = account.news] in .news(await news.next()) }
    }

    /// One timer frees the memory of expired results, and none runs while there are no results. It
    /// wakes once per lifetime at most, so a result may stay in memory for up to two, but nobody
    /// can fetch it after one.
    private mutating func setTimer(in tasks: inout Tasks) {
        isTimerSet = true
        let instant = account.clock.now.advanced(by: account.limits.resultLifetime)
        tasks.addTask { [clock = account.clock] in
            try? await clock.sleep(until: instant, tolerance: nil)
            return .resultsExpired
        }
    }

    // MARK: Commands

    private mutating func receive(_ request: Account<Worker, C>.Request, in tasks: inout Tasks) {
        switch request {
        case .subscribe(let subscriber):
            store.releasePlace(of: subscriber.agent.id)
            addStream(subscriber, in: &tasks)
        case .perform(let operation):
            let earlier = earlier(operation)
            if case .none = earlier { return waiting.append(operation) }
            releasePlace(of: operation)
            if let event = earlier.event(for: operation.id) { send(event, to: operation.agent.id) }
        case .follow(let operation, let subscriber):
            let earlier = earlier(operation)
            if case .none = earlier { waiting.append(operation) } else { releasePlace(of: operation) }
            if let event = earlier.event(for: operation.id) {
                _ = subscriber.events.trySend(event)
                subscriber.end()
            } else {
                watch(Stream(subscriber: subscriber, isOpen: true, operation: operation.id), in: &tasks)
            }
        }
    }

    /// What became of the command that used the same key before.
    private enum Earlier {
        /// There was none, or nothing was done.
        case none
        case unfinished
        case finished(Outcome)
        case otherCommand

        /// What answers the new command at once.
        func event(for id: OperationID) -> Event? {
            switch self {
            case .none, .unfinished: nil
            case .finished(let outcome): .finished(id, outcome)
            case .otherCommand: .keyReused(id)
            }
        }
    }

    private func earlier(_ operation: Operation<Command>) -> Earlier {
        let first: Command
        var outcome: Outcome?
        if let running, !running.isAbandoned, running.operation.id == operation.id {
            first = running.operation.command
        } else if let same = waiting.first(where: { $0.id == operation.id }) {
            first = same.command
        } else if let entry = store.entry(operation.id, now: account.clock.now), entry.outcome.isFinal {
            first = entry.command
            outcome = entry.outcome
        } else {
            return .none
        }
        if first != operation.command { return .otherCommand }
        return outcome.map { .finished($0) } ?? .unfinished
    }

    /// Call it once, when the command no longer waits. A followed one may keep its place for its stream.
    private func releasePlace(of operation: Operation<Command>) {
        if let place = operation.place { place.leave() } else { store.releasePlace(of: operation.agent.id) }
    }

    private mutating func startNext(in tasks: inout Tasks) {
        guard running == nil, !waiting.isEmpty, store.isOpen else { return }
        let next = Running(operation: waiting.removeFirst())
        running = next
        releasePlace(of: next.operation)
        tasks.addTask { [account] in .finished(await account.carryOut(next.operation, unless: next.stop)) }
    }

    /// Keeps the outcome before sending it, so an agent that hears of it can fetch it.
    ///
    /// A read with a stream of its own goes there only, and is forgotten if that is gone.
    private mutating func report(_ outcome: Outcome, of operation: Operation<Command>) {
        if !operation.isPrivate {
            let expires = account.clock.now.advanced(by: account.limits.resultLifetime)
            store.keep(outcome, of: operation.command, as: operation.id, for: operation.agent.id, until: expires)
            hasResults = true
        }
        for (number, stream) in streams where stream.operation == operation.id {
            streams[number] = nil
            _ = stream.subscriber.events.trySend(.finished(operation.id, outcome))
            stream.subscriber.end()
        }
        if !operation.isPrivate { send(.finished(operation.id, outcome), to: operation.agent.id) }
    }

    /// Stops the reads of `agent`, except those that somebody follows, or everyone's.
    private mutating func stopReads(of agent: AgentID?, because reason: Outcome.Reason) {
        stopReads(because: reason) { agent == nil || ($0.agent.id == agent && !$0.isFollowed) }
    }

    private mutating func stopReads(because reason: Outcome.Reason, where isMeant: (Operation<Command>) -> Bool) {
        func isUnwanted(_ operation: Operation<Command>) -> Bool { operation.command.isRead && isMeant(operation) }
        var stopped = waiting.filter(isUnwanted)
        waiting.removeAll(where: isUnwanted)
        for operation in stopped { releasePlace(of: operation) }
        if let current = running, !current.isAbandoned, isUnwanted(current.operation) {
            running?.isAbandoned = true
            current.stop.finish()
            stopped.insert(current.operation, at: 0)
        }
        for operation in stopped { report(.notDone(reason), of: operation) }
    }

    // MARK: Streams

    private mutating func addStream(_ subscriber: Subscriber<Worker.Reply>, in tasks: inout Tasks) {
        guard streams.values.count(where: { $0.operation == nil && $0.subscriber.agent.id == subscriber.agent.id }) < account.limits.streamsPerAgent
        else {
            _ = subscriber.events.trySend(.refused(.tooManyStreams))
            return subscriber.end()
        }
        let number = watch(Stream(subscriber: subscriber), in: &tasks)
        check(subscriber, number, in: &tasks)
    }

    @discardableResult
    private mutating func watch(_ stream: Stream, in tasks: inout Tasks) -> Int {
        lastStream += 1
        let number = lastStream
        streams[number] = stream
        tasks.addTask {
            await stream.subscriber.waitUntilEnded()
            return .streamEnded(number)
        }
        return number
    }

    private func check(_ subscriber: Subscriber<Worker.Reply>, _ number: Int, in tasks: inout Tasks) {
        tasks.addTask { [account] in .checkedStream(number, await account.streamRefusal(for: subscriber.agent)) }
    }

    /// Never waits for an agent: a stream with no room is ended, which its own task then reports
    /// as ``Step/streamEnded(_:)``.
    private func send(_ event: Event, to agent: AgentID, tokenID: String? = nil) {
        for stream in streams.values where stream.isOpen && stream.operation == nil && stream.subscriber.agent.id == agent
            && (tokenID == nil || stream.subscriber.agent.tokenID == tokenID) {
            if !stream.subscriber.events.trySend(event) { stream.subscriber.end() }
        }
    }

    private func isListening(_ agent: Agent) -> Bool {
        streams.values.contains { $0.isOpen && $0.operation == nil && $0.subscriber.agent == agent }
    }

    private mutating func endStream(_ number: Int) {
        guard let stream = streams.removeValue(forKey: number) else { return }
        stream.subscriber.end()
        if stream.isOpen, stream.operation == nil, !isListening(stream.subscriber.agent) {
            account.worker.listening(false, stream.subscriber.agent)
        }
        let agent = stream.subscriber.agent.id
        if let operation = stream.operation {
            stopReads(because: .nobodyWaiting) { $0.id == operation }
        } else if !streams.values.contains(where: { $0.operation == nil && $0.subscriber.agent.id == agent }) {
            stopReads(of: agent, because: .nobodyWaiting)
        }
    }

    // MARK: Shutdown

    /// Runs when no task waits on the queue. After `close`, nothing can be added to it, so nothing
    /// is left behind.
    private mutating func shutDown(in tasks: inout Tasks) {
        isClosing = true
        account.close()
        while let request = account.queue.tryNext() { receive(request, in: &tasks) }
        stopReads(of: nil, because: .shuttingDown)
        let changes = waiting
        waiting = []
        for operation in changes {
            releasePlace(of: operation)
            report(.notDone(.shuttingDown), of: operation)
        }
        // Now, not after the running change: the server waits for its connections to close.
        for stream in streams.values { stream.subscriber.end() }
        streams = [:]
    }
}
