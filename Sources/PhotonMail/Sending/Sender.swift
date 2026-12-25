package import AuditLog
import HTTPCore
package import IMAP
package import MailTransport
package import Outbox
package import Policy
package import SMTP
import Synchronization

/// How one account sends.
package struct SendingAccount: Sendable {
    /// Its transport must use TLS and have checked the server's certificate.
    let connector: any MailConnector
    /// Recipients in a day, for all agents together.
    let limit: AccountLimit
    let name: ClientName
    let report: @Sendable (ConnectionProblem?) -> Void
    let credentials: @Sendable () async throws -> Credentials

    /// - Parameters:
    ///   - report: told for each connection why it failed, or `nil` if the server works. For the owner. It must
    ///     return at once.
    ///   - credentials: called for each connection. The result isn't kept.
    package init(
        connector: any MailConnector, limit: AccountLimit = .standard, name: ClientName = .anonymous,
        report: @escaping @Sendable (ConnectionProblem?) -> Void = { _ in }, credentials: @escaping @Sendable () async throws -> Credentials
    ) {
        self.connector = connector
        self.limit = limit
        self.name = name
        self.report = report
        self.credentials = credentials
    }
}

package struct SendingSettings: Sendable {
    package var outbox = MessageOutbox.Settings()
    /// How long a connection may take to open.
    package var connectTime = Duration.seconds(30)
    /// The wait after a failed connection, doubled each time up to the longest.
    package var firstWait = Duration.seconds(10)
    package var longestWait = Duration.seconds(120)
    /// The same after a refused login, because servers lock accounts that try too often. Each message has only one
    /// attempt, so this holds back the next ones.
    package var firstLoginWait = Duration.seconds(60)
    package var longestLoginWait = Duration.seconds(15 * 60)
    /// How often it looks for messages that expired or may be tried again. Never, if there are none.
    package var checkTime = Duration.seconds(10)
    /// How long a message on its way may take when the server stops. The same as PhotonHTTP's own limit.
    package var stopTime = Duration.seconds(10)

    package init() {}
}

/// Sends what the outbox says is ready: one message at a time for each account, the oldest first.
///
/// The connection is opened first, so a server that can't be reached doesn't use up the approval. It is tried
/// again, less and less often, until the message expires in the outbox. Once a connection is open there is one
/// attempt, as the outbox has it.
///
/// It decides nothing. The outbox and the ledger do, and nothing goes out in another way.
final class Sender<C: Clock>: Sendable where C.Duration == Duration {
    private enum Step: Sendable {
        /// Something has changed, or the task was cancelled.
        case changed(Bool)
        case checkTime
        /// An attempt has ended.
        case tried(Policy.AccountName, Finding)
        case outOfTime
    }

    /// What an attempt showed about the server.
    private enum Finding: Sendable { case works, fails, refusesLogin, nothing }

    /// One account's connections. Only the task in ``run()`` touches it.
    private struct Line {
        let account: SendingAccount
        /// Set while a message is being sent. Finishing it gives up a connection that isn't open yet.
        var giveUp: BoundedAsyncQueue<Void>?
        var failures = 0
        /// The last failure was a refused login.
        var isLogin = false
        var notBefore: C.Instant?
    }

    private let desk: SendingDesk
    private let accounts: [Policy.AccountName: SendingAccount]
    private let settings: SendingSettings
    private let clock: C
    private let tell: @Sendable (Submissions.News) -> Void
    private let isStopping = Atomic(false)

    /// - Parameter tell: passes on what became of a message. It must return at once.
    init(
        desk: SendingDesk, accounts: [Policy.AccountName: SendingAccount], settings: SendingSettings, clock: C,
        tell: @escaping @Sendable (Submissions.News) -> Void
    ) {
        precondition(settings.checkTime > .zero && settings.firstWait > .zero && settings.stopTime >= .zero)
        self.desk = desk
        self.accounts = accounts
        self.settings = settings
        self.clock = clock
        self.tell = tell
    }

    /// Starts no more messages. ``run()`` returns when the ones on their way have a result, which it waits
    /// for no longer than ``SendingSettings/stopTime``. Then it breaks them off, and their results are
    /// written down as they are.
    func stop() {
        isStopping.store(true, ordering: .sequentiallyConsistent)
        desk.submissions.wake()
    }

    private var hasStopped: Bool { isStopping.load(ordering: .sequentiallyConsistent) }

    /// Sends until ``stop()`` or cancellation. Call it once. The ledger and the audit log must run longer.
    func run() async {
        await withTaskGroup(of: Step.self) { tasks in
            var lines = accounts.mapValues { Line(account: $0) }
            var (isChecking, isEnding) = (false, false)
            func waitForChange() { tasks.addTask { [changes = desk.submissions.changes] in .changed(await changes.next() != nil) } }
            func wait(_ time: Duration, _ step: Step) {
                tasks.addTask { [clock] in
                    try? await clock.sleep(until: clock.now.advanced(by: time), tolerance: nil)
                    return step
                }
            }

            waitForChange()
            while true {
                if hasStopped {
                    if !isEnding {
                        isEnding = true
                        for line in lines.values { line.giveUp?.finish() }
                        wait(settings.stopTime, .outOfTime)
                    }
                    if lines.values.allSatisfy({ $0.giveUp == nil }) { break }
                } else {
                    await desk.outbox.removeExpired()
                    for name in lines.keys { startNext(name, &lines, in: &tasks) }
                    if !isChecking, desk.submissions.isBusy {
                        isChecking = true
                        wait(settings.checkTime, .checkTime)
                    }
                }
                for news in desk.submissions.takeNews() { tell(news) }

                switch await tasks.next() {
                case .changed(true): waitForChange()
                // Cancelled, and so is everything on its way.
                case .changed(false): isStopping.store(true, ordering: .sequentiallyConsistent)
                case .checkTime: isChecking = false
                case .tried(let name, let finding): end(name, &lines, finding)
                case .outOfTime: tasks.cancelAll()
                case nil: return
                }
            }
            tasks.cancelAll()
        }
        for news in desk.submissions.takeNews() { tell(news) }
    }

    private func startNext(_ name: Policy.AccountName, _ lines: inout [Policy.AccountName: Line], in tasks: inout TaskGroup<Step>) {
        guard let line = lines[name], line.giveUp == nil, line.notBefore.map({ $0 <= clock.now }) ?? true,
              let message = desk.submissions.nextReady(in: name)
        else { return }
        let giveUp = BoundedAsyncQueue<Void>(capacity: 1)
        lines[name]?.giveUp = giveUp
        tasks.addTask { .tried(name, await self.send(message, line.account, over: line.account.connector, unless: giveUp)) }
    }

    private func end(_ name: Policy.AccountName, _ lines: inout [Policy.AccountName: Line], _ finding: Finding) {
        guard var line = lines[name] else { return }
        line.giveUp = nil
        switch finding {
        case .nothing: break
        case .works: (line.failures, line.notBefore) = (0, nil)
        case .fails, .refusesLogin:
            let isLogin = finding == .refusesLogin
            if line.isLogin != isLogin { (line.failures, line.isLogin) = (0, isLogin) }
            let (first, longest) = isLogin ? (settings.firstLoginWait, settings.longestLoginWait) : (settings.firstWait, settings.longestWait)
            line.notBefore = clock.now.advanced(by: min(longest, first * (1 << min(line.failures, 16))))
            line.failures += 1
        }
        lines[name] = line
    }

    // MARK: One attempt

    private enum Opening<Transport: Sendable>: Sendable {
        case opened(Transport, Credentials)
        case failed(ConnectionProblem)
        case unwanted
    }

    /// Returns what it showed about the server. What became of the message comes from the outbox.
    private func send<Connector: MailConnector>(
        _ message: Submissions.Ready, _ account: SendingAccount, over connector: Connector, unless giveUp: BoundedAsyncQueue<Void>
    ) async -> Finding {
        do {
            guard let (transport, credentials) = await connect(account, connector, unless: giveUp) else { return .fails }
            return try await MailConnection.run(over: transport, clock: clock) { input, output in
                // It may have been cancelled meanwhile.
                guard !hasStopped, desk.submissions.startSending(message.id) else { return .nothing }
                let delivery = MessageDelivery(input: input, output: output, clock: clock, name: account.name, credentials: credentials)
                // The outbox reports the result, also if it refuses.
                _ = try? await desk.outbox.send(message.outboxID, through: delivery)
                var finding = Finding.nothing
                delivery.result?.tell { problem in
                    account.report(problem)
                    finding = switch problem {
                    case nil: .works
                    case .loginRefused: .refusesLogin
                    default: .fails
                    }
                }
                return finding
            }
        } catch {
            // Not a TLS connection.
            account.report(ConnectionProblem(error))
            return .fails
        }
    }

    /// `nil` if it failed, took too long, or isn't wanted any more.
    private func connect<Connector: MailConnector>(
        _ account: SendingAccount, _ connector: Connector, unless giveUp: BoundedAsyncQueue<Void>
    ) async -> (Connector.Transport, Credentials)? {
        await withTaskGroup(of: Opening<Connector.Transport>.self) { group in
            group.addTask {
                do {
                    let credentials = try await account.credentials()
                    return .opened(try await connector.connect(), credentials)
                } catch {
                    return .failed(ConnectionProblem(error))
                }
            }
            group.addTask { [clock, settings] in
                try? await clock.sleep(until: clock.now.advanced(by: settings.connectTime), tolerance: nil)
                return .failed(.timedOut)
            }
            group.addTask {
                _ = await giveUp.next()
                return .unwanted
            }
            let first = await group.next()
            // Cancelling makes the others fail too, which isn't a problem of the server.
            if case .failed(let problem) = first, !Task.isCancelled, !hasStopped { account.report(problem) }
            group.cancelAll()
            // One that opened too late.
            while let late = await group.next() { if case .opened(let transport, _) = late { await transport.close(.abort) } }
            guard case .opened(let transport, let credentials) = first else { return nil }
            return (transport, credentials)
        }
    }
}

/// What must go on after PhotonHTTP has stopped the mail system: the sender, what people decided, and the ledger and the
/// audit log that take down the results.
///
/// PhotonHTTP cancels its components as soon as the last connection is closed. A message that is on its way then
/// would be broken off with an unknown result. So this isn't part of the component: the program runs the server
/// inside ``run(_:)``.
package struct MailBackground: Sendable {
    let log: AuditLog
    let ledger: SendLedger?
    /// Why nothing can be sent until PhotonMail is started again: the ledger couldn't be read at the start.
    package var ledgerProblem: LedgerError? = nil
    let sender: (any BackgroundSender)?
    /// `nil` if nobody can sign in.
    var people: PeopleAccess? = nil

    /// Runs `serve`, which must run the server until it has stopped, and everything else around it.
    ///
    /// Afterwards it waits until a message on its way has a result that is written down, for no longer than
    /// ``SendingSettings/stopTime`` from when the server began to drain. If the calling task is cancelled, it breaks
    /// off at once, so don't do that to shut down.
    package func run(_ serve: () async throws -> Void) async throws {
        // Kept until the end, because an error that leaves a group cancels the tasks in it.
        var failure: (any Error)?
        await withTaskGroup(of: Void.self) { logging in
            logging.addTask { await log.run() }
            await withTaskGroup(of: Void.self) { counting in
                if let ledger { counting.addTask { await ledger.run() } }
                await withTaskGroup(of: Void.self) { sending in
                    if let sender { sending.addTask { await sender.run() } }
                    if let people { sending.addTask { await people.desk.run() } }
                    if let decisions = people?.decisions { sending.addTask { await decisions.run() } }
                    do { try await serve() } catch { failure = error }
                    sender?.stop()
                    people?.desk.stop()
                    people?.decisions?.stop()
                }
                counting.cancelAll()
            }
            logging.cancelAll()
        }
        if let failure { throw failure }
    }
}

/// A ``Sender`` with any clock.
protocol BackgroundSender: Sendable {
    func run() async
    func stop()
}

extension Sender: BackgroundSender {}
