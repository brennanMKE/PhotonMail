import AgentInterface
package import HTTPCore

extension PhotonMail {
    /// The agents, tokens and roles of `configuration`, without any mailbox: PhotonMail can't store the
    /// password of an account yet (#0010, #0030). Agents see the accounts that they have a role for,
    /// and every command says that the account isn't connected.
    package static func configured(_ configuration: MailConfiguration) throws -> PhotonMail {
        let tokens = TokenRegistry()
        for token in configuration.agents.flatMap(\.tokens) { try tokens.add(token) }
        var accounts: [AgentID: [AccountID]] = [:]
        for agent in configuration.agents {
            accounts[AgentID(agent.name)] = agent.roles.map { AccountID($0.account.description) }
        }
        var workers: [AccountID: UnconnectedWorker] = [:]
        for account in configuration.accounts { workers[AccountID(account.name.description)] = UnconnectedWorker() }

        let handOff = MailHandOff(
            workers: workers, secret: .random(), clock: ContinuousClock(), isTokenValid: { tokens.isValid($0) })
        let service = MailService(handOff: handOff, tokens: tokens, clock: ContinuousClock()) { [accounts] in accounts[$0] ?? [] }
        var settings = Configuration()
        settings.access.allowsRemoteConnections = configuration.listening?.isLoopback == false
        settings.access.hostNames = configuration.listening?.names ?? []
        return try PhotonMail(configuration: settings, service: service)
    }
}

/// An account whose mailbox PhotonMail can't reach yet. It answers the same to everything, so it tells
/// nothing about the role, and writes no audit record, because no mail is read.
struct UnconnectedWorker: MailWorker {
    static let refusal = "PhotonMail isn't connected to this account's mailbox yet, so nothing was read or changed. "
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
