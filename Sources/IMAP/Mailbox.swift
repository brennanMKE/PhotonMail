package import HTTPCore
package import MailTransport
import Synchronization

/// Opens connections to one account's server. The transport must use TLS and have checked that the
/// certificate is valid for the server's name.
package protocol MailConnector: Sendable {
    associatedtype Transport: ByteStreamTransport
    func connect() async throws -> Transport
}

extension TLSMailConnector: MailConnector {}

/// Why an account can't be used now.
package enum MailboxError: Error, Sendable, Equatable {
    /// The server refused the login. `serverText` is for the owner only.
    case loginFailed(serverText: String)
    case cannotConnect
    /// It failed a moment ago, and isn't tried again yet.
    case waiting(Duration)
    /// Too many requests are waiting.
    case busy
    case closed
}

/// One account's connection: opened when it is needed, kept for a while, and then closed.
///
/// There is at most one connection for commands. ``run()`` owns it, and ``use(canRepeat:_:)`` gives it work, one
/// piece at a time.
///
/// ``watch(_:settings:receive:)`` has a connection of its own for each folder.
package final class Mailbox<Connector: MailConnector, C: Clock>: Sendable where C.Duration == Duration {
    package typealias MailClient = Client<Connector.Transport, C>

    package struct Settings: Sendable {
        /// How long an unused connection stays open. Servers keep one for at least 30 minutes.
        package var idleTime: Duration = .seconds(300)
        package var connectTime: Duration = .seconds(30)
        /// The wait after a failed connection, doubled each time up to the longest.
        package var firstWait: Duration = .seconds(5)
        package var longestWait: Duration = .seconds(15 * 60)
        /// The same after a refused login, because servers lock accounts that try too often.
        package var firstLoginWait: Duration = .seconds(60)
        package var waitingLimit = 64

        package init() {}
    }

    private struct Job: Sendable {
        /// Does the work and reports success. Throws if the work failed.
        let perform: @Sendable (MailClient) async throws -> Void
        let fail: @Sendable (any Error) -> Void
        let canRepeat: Bool
        /// It may change the mailbox. Then it isn't stopped halfway because its caller went away.
        var isChange = false
        let cancellation: Cancellation
        /// The connection broke once during it.
        var isRepeat = false

        var isCancelled: Bool { cancellation.isCancelled.load(ordering: .relaxed) }
    }

    private final class Cancellation: Sendable {
        let isCancelled = Atomic(false)
        let signal = BoundedAsyncQueue<Void>(capacity: 1)

        func cancel() {
            isCancelled.store(true, ordering: .relaxed)
            _ = signal.trySend(())
        }
    }

    private enum Message: Sendable {
        case job(Job)
        /// The connection was unused for long enough. One that comes late closes a connection early,
        /// which does no harm.
        case idle
    }

    /// Most connections for commands that are opened in ``connectionPeriod``. Each needs a login, and a request that is
    /// given up or a broken answer ends one. Servers lock accounts that log in too often.
    static var connectionLimit: Int { 30 }
    static var connectionPeriod: Duration { .seconds(5 * 60) }

    /// What happened to the last connections. Used only by ``run()``.
    private struct Failures {
        var count = 0
        var isLogin = false
        var starts = StartLimit<C.Instant>(limit: connectionLimit, period: connectionPeriod)
    }

    private let connector: Connector
    let credentials: @Sendable () async throws -> Credentials
    let clock: C
    private let settings: Settings
    private let report: @Sendable (ConnectionProblem?) -> Void
    let reportWatching: @Sendable (ConnectionProblem?) -> Void
    let watchGate = WatchGate<C.Instant>()
    private let messages: BoundedAsyncQueue<Message>

    /// - Parameters:
    ///   - credentials: called for each new connection. The result isn't kept. It must have a time limit.
    ///   - report: told for each connection why it failed, or `nil` once it is logged in. For the owner. It must
    ///     return at once.
    ///   - reportWatching: the same for the connections of ``watch(_:settings:receive:)``.
    package init(
        connector: Connector, clock: C, settings: Settings = Settings(), report: @escaping @Sendable (ConnectionProblem?) -> Void = { _ in },
        reportWatching: @escaping @Sendable (ConnectionProblem?) -> Void = { _ in },
        credentials: @escaping @Sendable () async throws -> Credentials
    ) {
        self.connector = connector
        self.credentials = credentials
        self.clock = clock
        self.settings = settings
        self.report = report
        self.reportWatching = reportWatching
        messages = BoundedAsyncQueue(capacity: settings.waitingLimit)
    }

    /// Runs `body` with a connection that is logged in, and returns its result.
    ///
    /// If the connection breaks, `body` runs once more on a new one, unless `canRepeat` is `false`. Pass
    /// that when it hands on results before it ends.
    package func use<Result: Sendable>(
        canRepeat: Bool = true, _ body: @escaping @Sendable (MailClient) async throws -> Result
    ) async throws -> Result {
        try await enqueue(canRepeat: canRepeat, isChange: false, body)
    }

    /// Runs `body` with a ``Changer``, the only thing that can change the mailbox. This is the only way to
    /// get one.
    ///
    /// **`body` runs at most once,** whatever happens to the connection. Return the ``ChangeResult``, and do
    /// nothing after a change that can throw, or its result is lost.
    ///
    /// Cancelling the caller has no effect once `body` runs, because stopping a change halfway would only
    /// make it uncertain. If this throws ``MailboxError/cannotConnect``, `loginFailed`, `waiting` or `busy`,
    /// `body` didn't run.
    package func change<Result: Sendable>(
        _ body: @escaping @Sendable (Changer<Connector.Transport, C>) async throws -> Result
    ) async throws -> Result {
        try await enqueue(canRepeat: false, isChange: true) { try await body(Changer($0)) }
    }

    private func enqueue<Result: Sendable>(
        canRepeat: Bool, isChange: Bool, _ body: @escaping @Sendable (MailClient) async throws -> Result
    ) async throws -> Result {
        let cancellation = Cancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Result, any Error>) in
                let job = Job(
                    perform: { continuation.resume(returning: try await body($0)) }, fail: { continuation.resume(throwing: $0) },
                    canRepeat: canRepeat, isChange: isChange, cancellation: cancellation)
                if !messages.trySend(.job(job)) { continuation.resume(throwing: MailboxError.busy) }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    // MARK: Running

    /// Serves requests until the task is cancelled. Call it once.
    package func run() async {
        var failures = Failures()
        var retryAt: C.Instant?
        while let message = await messages.next() {
            guard case .job(let job) = message else { continue }
            guard !job.isCancelled else {
                job.fail(CancellationError())
                continue
            }
            if let retryAt, clock.now < retryAt {
                job.fail(MailboxError.waiting(clock.now.duration(to: retryAt)))
                continue
            }
            await serve(job, &failures)
            retryAt = failures.count == 0 ? nil : clock.now.advanced(by: wait(after: failures))
        }
        // Nobody will answer these.
        messages.finish()
        while let message = messages.tryNext() {
            if case .job(let job) = message { job.fail(MailboxError.closed) }
        }
    }

    private func wait(after failures: Failures) -> Duration {
        let first = failures.isLogin ? settings.firstLoginWait : settings.firstWait
        return min(settings.longestWait, first * (1 << min(failures.count - 1, 16)))
    }

    /// Does `first`, and what comes after it while the connection stays open.
    private func serve(_ first: Job, _ failures: inout Failures) async {
        var next: Job? = first
        while let job = next { next = await connectAndServe(job, &failures) }
    }

    /// Returns a job that has to be repeated, because the connection broke during it.
    private func connectAndServe(_ first: Job, _ failures: inout Failures) async -> Job? {
        if let instant = failures.starts.start(at: clock.now) {
            first.fail(MailboxError.waiting(clock.now.duration(to: instant)))
            return nil
        }
        // Every job must get exactly one answer. This one has none yet.
        var current: Job? = first
        var loginText: String?
        do {
            // First, so that nothing is connected for an account without a password.
            let credentials = try await credentials()
            let transport = try await connect()
            return try await MailConnection.run(over: transport, clock: clock) { input, output in
                let client = MailClient(input: input, output: output, clock: clock)
                let login = try await client.logIn(credentials)
                guard login.condition == .ok else {
                    loginText = login.serverText
                    throw MailboxError.loginFailed(serverText: login.serverText)
                }
                failures.count = 0
                report(nil)
                while let job = current {
                    current = nil
                    switch await perform(job, client, transport) {
                    case .canGoOn: current = await nextJob()
                    case .mustClose: return nil
                    case .mustRepeat:
                        var job = job
                        job.isRepeat = true
                        return job
                    }
                }
                _ = try? await client.perform(.logout)
                return nil
            }
        } catch {
            failures.count = (failures.isLogin == (loginText != nil) ? failures.count : 0) + 1
            failures.isLogin = loginText != nil
            let reason: MailboxError = Task.isCancelled ? .closed : loginText.map { .loginFailed(serverText: $0) } ?? .cannotConnect
            // One that ends because PhotonMail stops isn't a problem.
            if !Task.isCancelled { report(Self.problem(error)) }
            current?.fail(reason)
            return nil
        }
    }

    static func problem(_ error: any Error) -> ConnectionProblem {
        switch error {
        case MailboxError.loginFailed: .loginRefused
        // Only the time limit in `connect()` gives this.
        case MailboxError.cannotConnect: .timedOut
        case is CommandRefusal: .loginNotSupported
        case let error as SessionError:
            switch error {
            case .closedByServer: .turnedAway
            case .timedOut: .timedOut
            case .notSecure: .notSecure
            case .connectionLost, .closed, .cancelled: .connectionLost
            case .unreadable, .protocolViolation, .folderRebuilt: .unexpectedAnswer
            }
        default: ConnectionProblem(error)
        }
    }

    private enum Outcome { case canGoOn, mustClose, mustRepeat }

    private nonisolated(nonsending) func perform(_ job: Job, _ client: MailClient, _ transport: Connector.Transport) async -> Outcome {
        await withTaskGroup(of: Void.self) { group in
            // A command can't be stopped halfway, so the connection goes with it.
            if !job.isChange { group.addTask { if await job.cancellation.signal.next() != nil { await transport.close(.abort) } } }
            defer { group.cancelAll() }
            do {
                try await job.perform(client)
                // The work can end well although the connection didn't, such as with an uncertain change.
                return client.session.state == .closed || client.session.isBusy ? .mustClose : .canGoOn
            } catch let error as SessionError {
                if Task.isCancelled {
                    job.fail(MailboxError.closed)
                } else if job.isCancelled, !job.isChange {
                    job.fail(CancellationError())
                } else if job.canRepeat, !job.isRepeat, isWorthRepeating(error) {
                    return .mustRepeat
                } else {
                    job.fail(error)
                }
                return .mustClose
            } catch {
                job.fail(error)
                // An answer may still be on its way, if the work stopped in the middle of it.
                return client.session.isBusy ? .mustClose : .canGoOn
            }
        }
    }

    private func isWorthRepeating(_ error: SessionError) -> Bool {
        // A server that closes an unused connection says goodbye first.
        if case .closedByServer = error { return true }
        return error.retry == .now
    }

    /// Waits for work until the connection has been unused for too long.
    private nonisolated(nonsending) func nextJob() async -> Job? {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { [clock, messages, settings] in
                guard (try? await clock.sleep(for: settings.idleTime)) != nil else { return }
                _ = messages.trySend(.idle)
            }
            defer { group.cancelAll() }
            while let message = await messages.next() {
                switch message {
                case .job(let job): return job
                case .idle: return nil
                }
            }
            return nil
        }
    }

    func connect() async throws -> Connector.Transport {
        try await withThrowingTaskGroup(of: Connector.Transport?.self) { group in
            group.addTask { [connector] in try await connector.connect() }
            group.addTask { [clock, settings] in
                try await clock.sleep(for: settings.connectTime)
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next(), let transport = first else { throw MailboxError.cannotConnect }
            return transport
        }
    }
}
