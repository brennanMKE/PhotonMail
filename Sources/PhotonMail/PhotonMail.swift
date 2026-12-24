package import AgentInterface
public import HTTPCore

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
/// It has no mail features yet, only a status, a test command and the event stream that carries
/// the command's result.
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
    }

    @usableFromInline let path: [UInt8]
    private let answer: @Sendable (HTTPRequest, RequestContext) async throws -> HTTPResponse
    private let work: @Sendable (ServerHandle) async -> Void

    /// Accepts no token, because they can't be configured yet. So every request under the path gets
    /// 401.
    public init(configuration: Configuration = Configuration()) throws(ConfigurationError) {
        try self.init(configuration: configuration, tokens: TokenRegistry())
    }

    /// With one new token, which works until the process ends. For trying PhotonMail out, until
    /// there is a configuration.
    package static func trial(configuration: Configuration = Configuration()) throws -> (mail: PhotonMail, token: AgentToken) {
        let token = AgentToken.random()
        let tokens = TokenRegistry()
        try tokens.add(StoredToken(agent: Agent(id: AgentID("trial"), tokenID: "trial"), hash: token.hash))
        return (try PhotonMail(configuration: configuration, tokens: tokens), token)
    }

    private init(configuration: Configuration, tokens: TokenRegistry) throws(ConfigurationError) {
        var random = SystemRandomNumberGenerator()
        // Results are only in memory, so a secret that changes with them is enough. The ledger (M5)
        // needs one that is kept.
        let secret = OperationSecret((0..<32).map { _ in random.next() as UInt8 })
        let handOff = MailHandOff(
            workers: [.test: EchoWorker()], secret: secret!, clock: ContinuousClock(),
            isTokenValid: { tokens.isValid($0) })
        let service = MailService(handOff: handOff, tokens: tokens, clock: ContinuousClock())
        try self.init(configuration: configuration, service: service)
    }

    /// For tests: with another worker or clock.
    package init<Worker, C>(
        configuration: Configuration = Configuration(), service: MailService<Worker, C>
    ) throws(ConfigurationError) {
        guard Self.isValid(configuration.path) else { throw .invalidPath(configuration.path) }
        let path = Array(configuration.path.utf8)
        self.path = path
        answer = { [access = configuration.access] request, context in
            // First, and the same for every reason and path, so it tells the sender nothing.
            guard access.allow(request, from: context.connection) else { return .mail(HTTPStatus(code: 403)) }
            return try await service.answer(request, below: path.count)
        }
        work = { await service.run(server: $0) }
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
