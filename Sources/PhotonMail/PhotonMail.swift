package import AgentInterface
package import AuditLog
public import HTTPCore
package import IMAP
package import MailCore
import MailTransport
package import Outbox
package import Policy

/// One account that agents can use.
package struct MailAccount<Connector: MailConnector, C: Clock>: Sendable where C.Duration == Duration {
    package let mailbox: IMAP.Mailbox<Connector, C>
    /// The account's own address, for the `From` of drafts and messages.
    package let sender: OutgoingMailbox
    /// `nil` if nothing can be sent from this account.
    package let sending: SendingAccount?

    package init(mailbox: IMAP.Mailbox<Connector, C>, sender: OutgoingMailbox, sending: SendingAccount? = nil) {
        self.mailbox = mailbox
        self.sender = sender
        self.sending = sending
    }
}

/// Mail for agents, inside a PhotonHTTP server.
///
/// Put it in the server's middleware chain, and not in `components:` too: the server finds it in
/// the chain and runs it. It answers requests under ``Configuration/path`` and passes all others
/// on unchanged.
///
/// It refuses requests from other machines, web pages and proxies: see ``AccessRules``. Don't put
/// it behind a reverse proxy.
///
/// Every request needs an agent's token, as `Authorization: Bearer <token>`. The checks run in this
/// order, and each refusal is the same for every path and method:
///
/// 1. ``AccessRules``: 403. First, so that strangers and web pages can't even try tokens. It
///    depends only on the connection and headers, never on the token.
/// 2. The token: 401. Before the path is looked at, so it doesn't tell which paths exist.
///
/// The pages below `/people` are for people with a browser, if the configuration names any: see ``PeopleSite``.
///
/// Agents read, change and submit mail through REST or MCP, as docs/API.md describes. Accounts and roles can't be configured
/// through the public interface yet, so ``init(configuration:)`` accepts nobody.
public struct PhotonMail: HTTPMiddleware, ServerComponent {
    public struct Configuration: Sendable {
        /// PhotonMail answers this path and everything below it.
        public var path = "/mail"
        /// Who gets an answer there. By default only programs on this machine.
        public var access = AccessRules()

        public init() {}
    }

    public enum ConfigurationError: Error, Hashable, Sendable {
        /// The path must start with `/`, must not end with one, and may have only letters, digits,
        /// `-`, `_` and `.` in its segments. Segments of only dots are not allowed.
        case invalidPath(String)
        /// Nobody can sign in with these settings.
        case invalidSignIn
    }

    @usableFromInline let path: [UInt8]
    private let answer: @Sendable (HTTPRequest, RequestContext) async throws -> HTTPResponse
    private let work: @Sendable (ServerHandle) async -> Void

    /// Accepts no token, because they can't be configured yet. So every request under the path gets
    /// 401.
    public init(configuration: Configuration = Configuration()) throws(ConfigurationError) {
        let tokens = TokenRegistry()
        let handOff = MailHandOff<DemoWorker, ContinuousClock>(
            workers: [:], secret: .random(), clock: ContinuousClock(), isTokenValid: { _ in false })
        try self.init(
            configuration: configuration, service: MailService(handOff: handOff, tokens: tokens, clock: ContinuousClock()) { _ in [] })
    }

    /// With one new token, which works until the process ends, and an account `demo` with invented mail.
    /// For trying PhotonMail out, until there is a configuration.
    package static func trial(configuration: Configuration = Configuration()) throws -> (mail: PhotonMail, token: AgentToken) {
        let token = AgentToken.random()
        let tokens = TokenRegistry()
        try tokens.add(StoredToken(agent: Agent(id: AgentID("trial"), tokenID: "trial"), hash: token.hash))
        let handOff = MailHandOff(
            workers: [DemoWorker.account: DemoWorker()], secret: .random(), clock: ContinuousClock(),
            isTokenValid: { tokens.isValid($0) })
        let service = MailService(handOff: handOff, tokens: tokens, clock: ContinuousClock()) { _ in [DemoWorker.account] }
        return (try PhotonMail(configuration: configuration, service: service), token)
    }

    /// Reads and changes mail in these accounts, and sends from those that can. ``run(server:)`` runs their mailboxes too, so
    /// nobody else may. **Run the server inside ``MailBackground/run(_:)``** of the returned background. It runs the log and the ledger.
    ///
    /// - Parameters:
    ///   - ledger: without one, nothing is sent. Never make a new one here: see ``SendLedger/create(folder:)``. It is read
    ///     here, before any request. If that fails, nothing is sent until PhotonMail is started again, and
    ///     ``MailBackground/ledgerProblem`` says why.
    ///   - tokens: Revoke one with ``MailService/revoke(_:)`` of the returned service.
    ///   - setup: for the pages where people sign in. Without it there are none.
    ///   - now: seconds since 1970.
    ///   - role: the agent's role for an account, or `nil` if it has none. Asked for every request and
    ///     command, so it must be quick, and it may change. If tokens change too, use
    ///     ``MailService/replaceTokens(with:beforeNew:)`` for both.
    package static func serving<Connector: MailConnector, C: Clock>(
        _ accounts: [Policy.AccountName: MailAccount<Connector, C>], log: AuditLog, ledger: SendLedger? = nil, tokens: TokenRegistry,
        clock: C, configuration: Configuration = Configuration(), limits: ReadingLimits = ReadingLimits(),
        sending settings: SendingSettings = SendingSettings(), watching: WatchSettings = WatchSettings(), people setup: PeopleSetup? = nil,
        now: @escaping @Sendable () -> Int64,
        role: @escaping @Sendable (AgentID, Policy.AccountName) -> Role?
    ) async throws(ConfigurationError) -> (mail: PhotonMail, service: MailService<ReadingWorker<Connector, C>, C>, background: MailBackground) {
        let sendingAccounts = accounts.compactMapValues(\.sending)
        let start = clock.now
        var memory: LedgerMemory?
        var ledgerProblem: LedgerError?
        do throws(LedgerError) { memory = try await ledger?.recall() } catch { ledgerProblem = error }
        let secret = memory.map { OperationSecret($0.secret) }
        let desk = ledger.map { ledger in
            SendingDesk(outbox: MessageOutbox(ledger: ledger, log: log, settings: settings.outbox) { submitter in
                guard let account = sendingAccounts[submitter.account] else { return nil }
                let agent = Agent(id: AgentID(submitter.agent.text), tokenID: submitter.tokenID)
                let found = role(agent.id, submitter.account)
                // Last, as below.
                guard let found, tokens.isValid(agent) else { return nil }
                return SendAuthority(role: found, accountLimit: account.limit)
            }, submissions: Submissions(remembering: memory?.sends ?? []) { start.duration(to: clock.now) }, secret: secret)
        }
        var workers: [AccountID: ReadingWorker<Connector, C>] = [:]
        var watches: [Policy.AccountName: WatchDesk] = [:]
        for (name, account) in accounts {
            let ownRole: @Sendable (Agent) -> Role? = { agent in
                let found = role(agent.id, name)
                // Last, because roles change after old tokens are revoked. The hand-off's check came before
                // the role was looked up.
                return tokens.isValid(agent) ? found : nil
            }
            let watch = WatchDesk(account: name, log: log, now: now, isValid: { tokens.isValid($0) }, role: ownRole)
            watches[name] = watch
            workers[AccountID(name.description)] = ReadingWorker(
                account: name, sender: account.sender, mailbox: account.mailbox, sending: account.sending == nil ? nil : desk, watching: watch,
                log: log, limits: limits, now: now, role: ownRole)
        }
        // In a fixed order, so that agents get the same list every time.
        let names = accounts.keys.sorted { $0.description < $1.description }
        let handOff = MailHandOff(workers: workers, secret: secret ?? .random(), clock: clock, isTokenValid: { tokens.isValid($0) }) { agent, account in
            names.contains { $0.description == account.name && role(agent, $0)?.account == $0 }
        }
        let service = MailService(handOff: handOff, tokens: tokens, clock: clock) { agent in
            names.filter { role(agent, $0)?.account == $0 }.map { AccountID($0.description) }
        }
        let sender = desk.map { desk in
            Sender(desk: desk, accounts: sendingAccounts, settings: settings, clock: clock) { news in
                handOff.tell(.submission(news.report), to: news.agent, in: AccountID(news.account.description))
            }
        }
        let people = setup.map { setup in
            let directory = PeopleDirectory(setup.configuration)
            var decisions: OwnerDecisions?
            if let ledger, let outbox = desk?.outbox, let folder = setup.configuration.dataFolder {
                decisions = OwnerDecisions(
                    directory: directory, outbox: outbox, ledger: ledger, log: log, used: UsedSignIns(dataFolder: folder), now: now, report: setup.report)
            }
            return PeopleAccess(
                directory: directory, desk: PeopleDesk(log: log, outbox: desk?.outbox, file: setup.file, now: now, report: setup.report),
                outbox: desk?.outbox, decisions: decisions, now: now)
        }
        var site: PeopleSite?
        if let setup, let people {
            do {
                site = try PeopleSite(setup, below: configuration.path, access: configuration.access, people: people, submissions: desk?.submissions)
            } catch {
                throw .invalidSignIn
            }
        }
        let mail = try PhotonMail(configuration: configuration, service: service, people: site) { [watches] server, serve in
            await withTaskGroup(of: Void.self) { group in
                for account in accounts.values { group.addTask { await account.mailbox.run() } }
                for (name, desk) in watches {
                    guard let mailbox = accounts[name]?.mailbox else { continue }
                    group.addTask {
                        await desk.run(mailbox, settings: watching) { news, agent in
                            await handOff.tell(.watch(news), to: agent, in: AccountID(name.description))
                        }
                    }
                }
                group.addTask {
                    await server.draining.wait()
                    sender?.stop()
                }
                await serve()
                group.cancelAll()
            }
        }
        return (mail, service, MailBackground(log: log, ledger: ledger, ledgerProblem: ledgerProblem, sender: sender, people: people))
    }

    /// Without pages for people.
    ///
    /// - Parameter around: runs what the workers need while the service runs, which is its last argument.
    package init<Worker, C>(
        configuration: Configuration = Configuration(), service: MailService<Worker, C>,
        around: @escaping @Sendable (_ server: ServerHandle, _ serve: () async -> Void) async -> Void = { await $1() }
    ) throws(ConfigurationError) {
        try self.init(configuration: configuration, service: service, people: nil, around: around)
    }

    private init<Worker, C>(
        configuration: Configuration, service: MailService<Worker, C>, people: PeopleSite?,
        around: @escaping @Sendable (_ server: ServerHandle, _ serve: () async -> Void) async -> Void
    ) throws(ConfigurationError) {
        guard Self.isValid(configuration.path) else { throw .invalidPath(configuration.path) }
        let path = Array(configuration.path.utf8)
        self.path = path
        answer = { [access = configuration.access] request, context in
            // Before everything else, because these pages have rules of their own and never accept a token.
            if let people, people.isMine(request.string(of: request.path)) { return try await people.answer(request, context: context) }
            // First, and the same for every reason and path, so it tells the sender nothing.
            guard access.allow(request, from: context.connection) else { return .mail(HTTPStatus(code: 403)) }
            return try await service.answer(request, below: path.count)
        }
        work = { server in await around(server) { await service.run(server: server) } }
    }

    @inlinable
    public func handle<Next: HTTPHandler>(
        _ request: HTTPRequest, context: RequestContext, next: Next
    ) async throws -> HTTPResponse {
        guard request.withSpan(of: request.path, { isMine($0) }) else {
            return try await next.handle(request, context: context)
        }
        return try await respond(to: request, context: context)
    }

    /// Runs the mail system until the server drains. It never throws, because that would stop the
    /// server.
    public func run(server: ServerHandle) async throws { await work(server) }

    @usableFromInline
    func respond(to request: HTTPRequest, context: RequestContext) async throws -> HTTPResponse {
        try await answer(request, context)
    }

    /// Compares the bytes as received. A path that would match only after decoding belongs to
    /// someone else, because another part of the server may read it differently.
    @inlinable
    func isMine(_ target: Span<UInt8>) -> Bool {
        guard target.count >= path.count else { return false }
        for index in path.indices where target[index] != path[index] { return false }
        return target.count == path.count || target[path.count] == 0x2F
    }

    private static func isValid(_ path: String) -> Bool {
        let segments = path.utf8.split(separator: 0x2F, omittingEmptySubsequences: false)
        guard segments.count > 1, segments[0].isEmpty else { return false }
        return segments.dropFirst().allSatisfy { segment in
            segment.contains { $0 != 0x2E } && segment.allSatisfy { byte in
                switch byte {
                case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x2E, 0x5F: true
                default: false
                }
            }
        }
    }
}
