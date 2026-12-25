package import AgentInterface
import AuditLog
package import HTTPCore
package import IMAP
import MailCore
import MailTransport
package import OpenIDConnect
import Outbox
import Policy
import Synchronization

extension ConfiguredMail {
    /// The same with real mail servers, over TLS.
    ///
    /// - Parameter isNamed: whether a certificate (DER) is for this name.
    package static func connected(
        _ configuration: MailConfiguration, passwords: any PasswordSource, now: @escaping @Sendable () -> Int64,
        report: @escaping @Sendable (String) -> Void, isNamed: @escaping @Sendable (_ certificate: [UInt8], _ name: String) -> Bool
    ) async throws(StartProblem) -> ConfiguredMail {
        try await connected(configuration, passwords: passwords, clock: ContinuousClock(), now: now, report: report) { server in
            TLSMailConnector(name: server.name, port: server.port, isNamed: isNamed)
        }
    }
}

/// PhotonMail with the agents, tokens and roles of a configuration, which can change while it runs.
///
/// With a ``PasswordSource``, ``connected(_:passwords:clock:sending:now:report:connector:)`` connects its accounts. Without one,
/// ``init(_:)`` connects none: agents see the accounts that they have a role for, and every command says that the
/// account isn't connected.
///
/// **Run the server inside ``run(_:)``.**
package struct ConfiguredMail: Sendable {
    /// What ``apply(_:)`` changed.
    package struct Change: Sendable, Equatable, CustomStringConvertible {
        /// IDs, in the order of the file.
        package let added: [String]
        package let revoked: [String]
        /// The names of agents that have other roles now.
        package let agents: [String]
        /// No token works, so nobody can connect.
        package let isClosed: Bool
        /// The names of people who can't sign in any more. Their sessions ended, and their waiting messages were dropped.
        package var peopleOut: [String] = []
        /// The names of people who can sign in now.
        package var peopleIn: [String] = []

        package var description: String {
            var parts: [String] = []
            if !peopleOut.isEmpty { parts.append("shut out \(ConfiguredMail.list(peopleOut))") }
            if !peopleIn.isEmpty { parts.append("let in \(ConfiguredMail.list(peopleIn))") }
            for (words, names) in [("revoked", revoked), ("new", added)] where !names.isEmpty {
                parts.append("\(words) \(ConfiguredMail.tokens(names))")
            }
            if !agents.isEmpty { parts.append("other roles for \(ConfiguredMail.list(agents))") }
            if parts.isEmpty { parts.append("no token or role is different") }
            if isClosed { parts.append("no token works now, so nobody can connect") }
            return parts.joined(separator: "; ")
        }
    }

    /// Why ``apply(_:)`` did no more than revoke tokens.
    package enum Reason: Equatable, Sendable, CustomStringConvertible {
        /// The keys of what can't change while PhotonMail runs.
        case needsRestart([String])
        case token(TokenRegistry.Problem)

        package var description: String {
            switch self {
            case .needsRestart(let keys): "these changes need a restart: \(keys.joined(separator: ", "))"
            case .token(.revoked(let id)):
                "the token \(ShownText.shortened(id)) was revoked or taken out since PhotonMail started, so it can't be used again "
                    + "without a restart. Make a new token with a new ID"
            case .token(.idInUse(let id)):
                "the ID \(ShownText.shortened(id)) was of another token or agent since PhotonMail started. Every token needs an ID of its own"
            case .token(.sameToken(let id)):
                "the token \(ShownText.shortened(id)) had another ID since PhotonMail started. Make a new token"
            case .token(.tooManyTokens):
                "there were more than \(TokenRegistry.capacity) tokens since PhotonMail started, with the revoked ones. This needs a restart"
            }
        }
    }

    /// ``apply(_:)`` couldn't use the configuration. Only what it takes away counts: its missing tokens are
    /// revoked, and everything else is as before.
    package struct Refusal: Error, Equatable, CustomStringConvertible {
        package let reason: Reason
        /// IDs. These tokens don't work any more.
        package let revoked: [String]
        /// IDs of tokens in the configuration that don't work, because they are new or were revoked before.
        package let unusedTokens: [String]
        /// The names of agents that would have other roles, but don't.
        package let unchangedAgents: [String]
        /// No token works, so nobody can connect.
        package let isClosed: Bool
        /// The names of people who can't sign in any more, as in ``Change/peopleOut``.
        package var peopleOut: [String] = []

        package var description: String {
            var text = revoked.isEmpty
                ? "no token had to be revoked" : "revoked \(ConfiguredMail.tokens(revoked))"
            if !peopleOut.isEmpty { text = "shut out \(ConfiguredMail.list(peopleOut)); " + text }
            if isClosed { text += "; no token works now, so nobody can connect" }
            text += ". Nothing else was applied"
            var parts: [String] = []
            if !unusedTokens.isEmpty { parts.append("the \(unusedTokens.count == 1 ? "token" : "tokens") \(ConfiguredMail.list(unusedTokens))") }
            if !unchangedAgents.isEmpty { parts.append("other roles for \(ConfiguredMail.list(unchangedAgents))") }
            if !parts.isEmpty { text += ", also not \(parts.joined(separator: " and "))" }
            return text + ": \(reason)"
        }
    }

    /// The roles of each agent, at most one for each account.
    private final class Roles: Sendable {
        private let agents: Mutex<[AgentID: [Role]]>

        init(_ agents: [AgentID: [Role]]) { self.agents = Mutex(agents) }

        var all: [AgentID: [Role]] {
            get { agents.withLock { $0 } }
            set { agents.withLock { $0 = newValue } }
        }

        func accounts(of agent: AgentID) -> [AccountID] { (all[agent] ?? []).map { AccountID($0.account.description) } }
        func role(of agent: AgentID, for account: Policy.AccountName) -> Role? { all[agent]?.first { $0.account == account } }
    }

    /// The people and agents of the configuration that is in use, for comparing it with the next one.
    private final class People: Sendable {
        private let current: Mutex<MailConfiguration>

        init(_ configuration: MailConfiguration) { current = Mutex(configuration) }

        var configuration: MailConfiguration {
            get { current.withLock { $0 } }
            set { current.withLock { $0 = newValue } }
        }
    }

    /// Why no account can be connected at all.
    package enum StartProblem: Error, Equatable, CustomStringConvertible {
        case noDataFolder
        /// It can't be the sender of a message.
        case address(account: String)
        /// A mistake in PhotonMail.
        case invalid

        package var description: String {
            switch self {
            case .noDataFolder:
                "\"dataFolder\" is missing: PhotonMail writes there what agents do with mail, and does nothing that it can't write down; "
                    + "for example \"dataFolder\": \"/var/lib/photonmail\""
            case .address(let account): "the \"address\" of the account \(ShownText.shortened(account)) can't be used as a sender"
            case .invalid: "the accounts can't be connected"
            }
        }
    }

    package let mail: PhotonMail
    /// `nil` if no account is connected.
    private let background: MailBackground?
    private let service: any TokenService
    private let tokens: TokenRegistry
    private let roles: Roles
    /// Who is in the configuration that is in use.
    private let people: People
    /// These never change.
    private let listening: MailConfiguration.Listening?
    private let accounts: [MailConfiguration.Account]
    private let dataFolder: String?
    private let signIn: MailConfiguration.SignInSettings?

    /// Connects no account.
    package init(_ configuration: MailConfiguration) throws {
        let (tokens, roles) = try Self.access(in: configuration)
        var workers: [AccountID: UnconnectedWorker] = [:]
        for account in configuration.accounts { workers[AccountID(account.name.description)] = UnconnectedWorker() }

        let handOff = MailHandOff(
            workers: workers, secret: .random(), clock: ContinuousClock(), isTokenValid: { tokens.isValid($0) },
            hasAccount: { roles.accounts(of: $0).contains($1) })
        let service = MailService(handOff: handOff, tokens: tokens, clock: ContinuousClock()) { roles.accounts(of: $0) }
        let mail = try PhotonMail(configuration: Self.settings(for: configuration), service: service)
        self.init(configuration, mail: mail, service: service, background: nil, tokens: tokens, roles: roles)
    }

    /// Connects every account, each when an agent first needs it. The audit log and the send ledger are in the
    /// `dataFolder`, which must have been checked.
    ///
    /// Without a ledger that can be read, nothing is sent, and ``ledgerProblem`` says why. None is made here.
    ///
    /// - Parameters:
    ///   - passwords: asked for each connection, and for nothing else.
    ///   - now: seconds since 1970.
    ///   - report: told when the server of an account can't be used, and when it works again. It has no secret and no
    ///     text from a server. It must return at once.
    ///   - provider: asks the identity providers where people sign in.
    ///   - connector: for one server. It must use TLS and check the certificate.
    package static func connected<Connector: MailConnector, C: Clock>(
        _ configuration: MailConfiguration, passwords: any PasswordSource, clock: C, sending: SendingSettings = SendingSettings(),
        now: @escaping @Sendable () -> Int64, report: @escaping @Sendable (String) -> Void,
        provider: any ProviderTransport = URLSessionProviderTransport(), connector: (MailConfiguration.Server) -> Connector
    ) async throws(StartProblem) -> ConfiguredMail where C.Duration == Duration {
        guard let dataFolder = configuration.dataFolder else { throw .noDataFolder }
        let reports = AccountReports(report)
        var accounts: [Policy.AccountName: MailAccount<Connector, C>] = [:]
        for account in configuration.accounts {
            guard let sender = try? OutgoingMailbox(address: account.address) else { throw .address(account: account.name.description) }
            let credentials: @Sendable () async throws -> Credentials = {
                try await PasswordRequest.credentials(for: account, from: passwords, clock: clock)
            }
            let mailbox = IMAP.Mailbox(
                connector: connector(account.imap), clock: clock, report: { reports.note($0, of: .imap, for: account) },
                reportWatching: { reports.note($0, of: .watching, for: account) }, credentials: credentials)
            // The reader has made sure that there is a limit if any role may send.
            let sending = account.limit.map { limit in
                SendingAccount(
                    connector: connector(account.smtp), limit: limit, report: { reports.note($0, of: .smtp, for: account) }, credentials: credentials)
            }
            accounts[account.name] = MailAccount(mailbox: mailbox, sender: sender, sending: sending)
        }
        let canSend = configuration.accounts.contains { $0.limit != nil }
        guard let (tokens, roles) = try? access(in: configuration) else { throw .invalid }
        var people: PeopleSetup?
        if let signIn = configuration.signIn {
            let file = SignInFile(dataFolder: dataFolder)
            do throws(SignInFile.Problem) {
                people = PeopleSetup(
                    configuration: configuration, signIn: signIn, secrets: try await file.prepare(), file: file, transport: provider, report: report)
            } catch {
                // Agents don't need it, so they go on.
                report("nobody can sign in, because of the file \(ShownText.quoted(dataFolder + "/" + SignInFile.name)): \(error)")
            }
        }
        do {
            let log = AuditLog(folder: dataFolder) { problem in
                report("the audit log in \(ShownText.quoted(dataFolder)): "
                    + (problem.map { "\($0). What can't be written down isn't done, so agents are refused" } ?? "it works again"))
            }
            let (mail, service, background) = try await PhotonMail.serving(
                accounts, log: log, ledger: canSend ? SendLedger(folder: LedgerSetup.folder(in: dataFolder)) : nil,
                tokens: tokens, clock: clock, configuration: settings(for: configuration), sending: sending, people: people, now: now
            ) { roles.role(of: $0, for: $1) }
            return ConfiguredMail(configuration, mail: mail, service: service, background: background, tokens: tokens, roles: roles)
        } catch {
            throw .invalid
        }
    }

    private static func access(in configuration: MailConfiguration) throws -> (TokenRegistry, Roles) {
        let tokens = TokenRegistry()
        _ = try tokens.replace(with: configuration.agents.flatMap(\.tokens))
        return (tokens, Roles(roles(in: configuration)))
    }

    private static func settings(for configuration: MailConfiguration) -> PhotonMail.Configuration {
        var settings = PhotonMail.Configuration()
        settings.access.allowsRemoteConnections = configuration.listening?.isLoopback == false
        settings.access.hostNames = configuration.listening?.names ?? []
        return settings
    }

    private init(
        _ configuration: MailConfiguration, mail: PhotonMail, service: any TokenService, background: MailBackground?, tokens: TokenRegistry,
        roles: Roles
    ) {
        (self.mail, self.service, self.background) = (mail, service, background)
        self.tokens = tokens
        self.roles = roles
        people = People(configuration)
        listening = configuration.listening
        accounts = configuration.accounts
        dataFolder = configuration.dataFolder
        signIn = configuration.signIn
    }

    package var isConnected: Bool { background != nil }

    /// Where people sign in. `nil` if they can't.
    package var peopleAddress: String? { background?.people == nil ? nil : signIn.map { $0.address + PeoplePaths.home } }

    /// Why nothing can be sent until PhotonMail is started again.
    package var ledgerProblem: LedgerSetup.Problem? { background?.ledgerProblem.map { LedgerSetup.Problem(reason: $0) } }

    /// Runs `serve`, which must run the server until it has stopped, with what sending and the audit log need around
    /// it. A message on its way then gets its result: see ``MailBackground/run(_:)``.
    package func run(_ serve: () async throws -> Void) async throws {
        if let background { try await background.run(serve) } else { try await serve() }
    }

    /// Uses the tokens and roles of `new` from now on. Only one task may call it.
    ///
    /// If something in `new` can't be used, it throws, and does one thing all the same: every token that isn't
    /// valid in `new` is revoked. That can only take access away, so it needs nothing else from `new`, and
    /// a token that leaked must not wait. New tokens and other roles could give access, so they count only
    /// together with everything else.
    ///
    /// The same goes for people. Somebody who isn't in `new` any more, is revoked there or is somebody else now loses their
    /// sessions, the tokens of their agents and their waiting messages, whatever else is in `new`.
    ///
    /// Tokens that aren't in `new` any more are revoked, then roles change, then new tokens are accepted.
    /// What agents can connect to stays as it is, so what was checked at the start for other machines
    /// still holds: TLS and names. A token was needed too, but without any, nobody gets in.
    package func apply(_ new: MailConfiguration) throws(Refusal) -> Change {
        let current = people.configuration
        let (old, newRoles) = (roles.all, Self.roles(in: new))
        let agents = Set(old.keys).union(newRoles.keys).filter { !Self.areSame(old[$0] ?? [], newRoles[$0] ?? []) }
            .map(\.name).sorted()
        let stored = new.agents.flatMap(\.tokens)

        let lost = current.people.filter { person in !person.isRevoked && !new.people.contains { $0.isSame(as: person) && !$0.isRevoked } }
        // First, because it needs nothing else. No page shows them anything from here on.
        let time = background?.people?.now() ?? 0
        background?.people?.directory.end(lost.map(\.id), at: time)

        let reason: Reason
        let keys = keysThatNeedARestart(new)
        if keys.isEmpty {
            do throws(TokenRegistry.Problem) {
                let change = try service.replaceTokens(with: stored) { roles.all = newRoles }
                drop(lost, current)
                background?.people?.directory.use(new, at: time)
                people.configuration = new
                let added = new.people.filter { person in !person.isRevoked && !current.people.contains { $0.isSame(as: person) && !$0.isRevoked } }
                return Change(
                    added: change.added, revoked: change.revoked, agents: agents, isClosed: tokens.isClosed, peopleOut: lost.map(\.name),
                    peopleIn: added.map(\.name))
            } catch {
                reason = .token(error)
            }
        } else {
            reason = .needsRestart(keys)
        }
        // Their agents too, even if the file still has the tokens, perhaps for somebody else.
        let names = Set(lost.map(\.name))
        let theirs = Set(current.agents.filter { agent in current.person(of: agent).map { names.contains($0.name) } ?? false }.map(\.name))
        let revoked = service.revokeTokens(except: stored.filter { !theirs.contains($0.agent.id.name) })
        drop(lost, current)
        // Otherwise the next change would shut them out once more.
        people.configuration.people.removeAll { names.contains($0.name) }
        throw Refusal(
            reason: reason, revoked: revoked, unusedTokens: stored.map(\.agent).filter { !tokens.isValid($0) }.map(\.tokenID),
            unchangedAgents: agents, isClosed: tokens.isClosed, peopleOut: lost.map(\.name))
    }

    /// The last step for people who were taken out. After their agents' tokens, so that no new message follows.
    private func drop(_ lost: [MailConfiguration.Person], _ old: MailConfiguration) {
        guard let people = background?.people else { return }
        people.desk.noteEnd(of: lost.compactMap { person in
            let messages = people.outbox?.removeAll(in: Set(old.accounts.filter { $0.person == person.name }.map(\.name))) ?? []
            return person.auditPerson.map { ($0, messages) }
        })
    }

    private static func roles(in configuration: MailConfiguration) -> [AgentID: [Role]] {
        Dictionary(uniqueKeysWithValues: configuration.agents.map { (AgentID($0.name), $0.roles) })
    }

    /// In any order.
    private static func areSame(_ one: [Role], _ other: [Role]) -> Bool {
        one.count == other.count && one.allSatisfy { other.contains($0) }
    }

    private func keysThatNeedARestart(_ new: MailConfiguration) -> [String] {
        var keys: [String] = []
        if let old = listening, let new = new.listening {
            if old.address != new.address { keys.append("listen.address") }
            if old.port != new.port { keys.append("listen.port") }
            if Set(old.names) != Set(new.names) { keys.append("listen.names") }
            if old.tls?.certificate != new.tls?.certificate { keys.append("listen.certificate") }
            if old.tls?.privateKey != new.tls?.privateKey { keys.append("listen.privateKey") }
        } else if listening != new.listening {
            keys.append("listen")
        }
        if dataFolder != new.dataFolder { keys.append("dataFolder") }
        if signIn != new.signIn { keys.append("signIn") }
        let others = people.configuration.people.filter { person in new.people.contains { $0.name == person.name && $0.id != person.id } }
        if !others.isEmpty { keys.append("people (\(Self.list(others.map(\.name))))") }
        if let directory = background?.people?.directory, !directory.hasRoom(for: new) { keys.append("people") }
        let changed = accounts.filter { !new.accounts.contains($0) }.map(\.name)
            + new.accounts.map(\.name).filter { name in !accounts.contains { $0.name == name } }
        if !changed.isEmpty { keys.append("accounts (\(Self.list(changed.map(\.description))))") }
        return keys
    }

    private static func tokens(_ ids: [String]) -> String { "\(ids.count == 1 ? "token" : "tokens"): \(list(ids))" }

    /// Names from the file, in quotes.
    private static func list(_ names: [String]) -> String {
        let shown = 20
        return names.prefix(shown).map { ShownText.shortened($0) }.joined(separator: ", ")
            + (names.count > shown ? " and \(names.count - shown) more" : "")
    }
}

/// A ``MailService`` for any kind of account.
private protocol TokenService: Sendable {
    func replaceTokens(with tokens: [StoredToken], beforeNew step: () -> Void) throws(TokenRegistry.Problem) -> TokenRegistry.Change
    func revokeTokens(except tokens: [StoredToken]) -> [String]
}

extension MailService: TokenService {}

/// An account whose mailbox PhotonMail can't reach yet. It answers the same to everything, so it tells
/// nothing about the role, and writes no audit record, because no mail is read.
struct UnconnectedWorker: MailWorker {
    static let refusal = "PhotonMail isn't connected to this account's mailbox yet, so nothing was read, changed or sent. "
        + "Tell your user. Trying again doesn't help."

    func perform(_ command: ReadingCommand, as id: OperationID, for agent: Agent) async throws(MailWorkError) -> ReadingReply {
        throw .refused(Self.refusal)
    }
}

/// Refuses every request whose `Host` isn't one of the names in the configuration, with the same 403 as
/// ``AccessRules``. Those always accept `localhost` and loopback addresses too.
package struct ListedNames: HTTPMiddleware {
    private let names: [[UInt8]]

    /// - Parameter names: in lower case. If it is empty, only ``AccessRules`` decide, which is for
    ///   loopback alone: a configuration for other machines always has names.
    package init(_ names: [String]) { self.names = names.map { Array($0.utf8) } }

    package func handle<Next: HTTPHandler>(
        _ request: HTTPRequest, context: RequestContext, next: Next
    ) async throws -> HTTPResponse {
        guard names.isEmpty || isAllowed(request) else { return .mail(HTTPStatus(code: 403)) }
        return try await next.handle(request, context: context)
    }

    /// Checks every place that names the host, and there has to be one.
    private func isAllowed(_ request: HTTPRequest) -> Bool {
        var isNamed = false
        if !request.authority.isEmpty {
            isNamed = true
            guard request.withSpan(of: request.authority, isListed) else { return false }
        }
        for value in request.headers.values(for: .host) {
            isNamed = true
            guard request.withSpan(of: value, isListed) else { return false }
        }
        return isNamed
    }

    /// - Parameter host: may have a port.
    private func isListed(_ host: Span<UInt8>) -> Bool {
        names.contains { name in
            guard host.count >= name.count else { return false }
            for index in name.indices {
                let byte = host[index]
                guard ((0x41...0x5A).contains(byte) ? byte | 0x20 : byte) == name[index] else { return false }
            }
            guard host.count > name.count else { return true }
            guard host[name.count] == 0x3A else { return false }
            for index in name.count + 1..<host.count where !(0x30...0x39).contains(host[index]) { return false }
            return true
        }
    }
}
