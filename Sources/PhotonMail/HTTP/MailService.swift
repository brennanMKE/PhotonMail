package import AgentInterface
import HTTPCore

/// Answers the requests that are PhotonMail's, and runs the mail system. docs/API.md describes them.
///
/// Without a valid token, every request gets the same 401. It knows nothing about roles, except which
/// accounts an agent has one for: the worker decides everything else.
///
/// No request waits for mail work: it only talks to the ``MailHandOff``. An MCP call is answered at once
/// with an event stream, and its result comes on that.
package struct MailService<Worker: MailWorker, C: Clock>: Sendable
where C.Duration == Duration, Worker.Command == ReadingCommand, Worker.Reply == ReadingReply {
    /// Largest body of a request.
    static var bodyLimit: Int { 64 * 1024 }

    package let handOff: MailHandOff<Worker, C>
    private let tokens: TokenRegistry
    private let accounts: @Sendable (AgentID) -> [AccountID]
    private let clock: C
    private let heartbeat: Duration

    /// - Parameters:
    ///   - tokens: The same ones that `handOff` checks again.
    ///   - accounts: Those that the agent has a role for. The others don't exist for it. Asked for each
    ///     request, so it must be quick, and it may change: see ``replaceTokens(with:beforeNew:)``.
    ///   - heartbeat: How often an event stream sends a comment. Without them, a stream that has
    ///     nothing to say wouldn't notice that its client is gone.
    package init(
        handOff: MailHandOff<Worker, C>, tokens: TokenRegistry, clock: C, heartbeat: Duration = .seconds(15),
        accounts: @escaping @Sendable (AgentID) -> [AccountID]
    ) {
        self.handOff = handOff
        self.tokens = tokens
        self.accounts = accounts
        self.clock = clock
        self.heartbeat = heartbeat
    }

    /// Refuses a token from now on: new requests get 401, its commands that haven't started are not
    /// done, and its open streams end. A command that is running goes on, unless it is a read that
    /// nobody waits for any more. Returns `false` if it isn't a valid token's ID.
    package func revoke(_ tokenID: String) -> Bool {
        guard tokens.revoke(tokenID) else { return false }
        // After the registry has changed, so that this check sees it.
        handOff.recheckStreams()
        return true
    }

    /// Makes `tokens` the only valid ones, or throws and changes nothing. Each one that isn't there any more
    /// is revoked, as by ``revoke(_:)``. Open streams of agents that lost their role end too.
    ///
    /// - Parameter step: changes the roles. It comes after the old tokens and before the new ones: see
    ///   ``TokenRegistry/replace(with:beforeNew:)``.
    package func replaceTokens(
        with tokens: [StoredToken], beforeNew step: () -> Void
    ) throws(TokenRegistry.Problem) -> TokenRegistry.Change {
        let change = try self.tokens.replace(with: tokens, beforeNew: step)
        handOff.recheckStreams()
        return change
    }

    /// Revokes each token that isn't one of `tokens`, as by ``revoke(_:)``, and changes nothing else. Returns
    /// their IDs. See ``TokenRegistry/revokeAll(except:)``.
    package func revokeTokens(except tokens: [StoredToken]) -> [String] {
        let revoked = self.tokens.revokeAll(except: tokens)
        handOff.recheckStreams()
        return revoked
    }

    // MARK: The component

    /// Returns when the mail system has ended: after draining, on cancellation, or on a failure.
    /// Requests get 503 from then on, and the server keeps running.
    func run(server: ServerHandle) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await server.draining.wait()
                handOff.shutDown()
            }
            await handOff.run()
            group.cancelAll()
        }
    }

    // MARK: Requests

    /// Answers a request whose path is PhotonMail's for its first `prefix` bytes.
    func answer(_ request: HTTPRequest, below prefix: Int) async throws -> HTTPResponse {
        // Before anything looks at the path, method or body.
        guard let agent = tokens.agent(for: request) else { return .unauthorized }
        let path = request.string(of: request.path).utf8.dropFirst(prefix)
        guard let (route, values) = Route.find(Substring(path)) else { return .notFound }
        guard request.method == route.method else {
            var response = HTTPResponse.problem(405, "method_not_allowed")
            response.headers.append(.allow, route.method == .post ? "POST" : "GET")
            return response
        }

        switch route {
        case .status:
            return handOff.isOpen ? .mail(json: ["status": "ok"]) : .refusal(.closed)
        case .accounts:
            return .mail(json: accountList(of: agent))
        case .mcp:
            return try await answerMCP(request, from: agent)
        case .command, .events, .operation, .content:
            // The same answer for an account without a role and one that doesn't exist.
            guard let name = values.first.flatMap({ Route.decoded($0) }), let account = account(name, of: agent) else { return .notFound }
            if route == .events {
                do { return .mail(events: try handOff.openStream(for: agent, on: account), clock: clock, heartbeat: heartbeat) }
                catch { return .refusal(error) }
            }
            if route == .command {
                guard let form = ReadingForm(rawValue: String(values[1])) else { return .notFound }
                return try await submit(form, request, from: agent, to: account)
            }
            guard let id = OperationID(values[1]), let outcome = handOff.result(of: id, for: agent, in: account) else { return .notFound }
            if route == .operation { return .mail(json: outcome.json(for: id)) }
            return outcome.file.map { .download($0) } ?? .notFound
        }
    }

    /// None if the token was revoked since the request came. That is asked last, because roles change after
    /// old tokens are revoked. So a revoked token never gets what a new role allows.
    private func accounts(of agent: Agent) -> [AccountID] {
        let found = accounts(agent.id)
        return tokens.isValid(agent) ? found : []
    }

    private func account(_ name: [UInt8], of agent: Agent) -> AccountID? {
        accounts(of: agent).first { $0.name.utf8.elementsEqual(name) }
    }

    private func accountList(of agent: Agent) -> JSONOutput {
        ["accounts": .array(accounts(of: agent).map { ["name": .string($0.name)] })]
    }

    private func submit(
        _ form: ReadingForm, _ request: HTTPRequest, from agent: Agent, to account: AccountID
    ) async throws -> HTTPResponse {
        // First, so a full or closed mail system costs no body.
        guard handOff.isOpen else { return .refusal(.closed) }
        guard request.hasJSONBody else { return .problem(415, "not_json", "Send application/json.") }
        let keys = request.values(of: "idempotency-key")
        guard keys.count <= 1 else { return .refusal(.invalidKey) }

        let body: ByteBuffer
        do { body = try await request.body.collect(upTo: Self.bodyLimit) }
        catch HTTPRequestBodyError.tooLarge { return .refusal(.commandTooLarge) }
        // The body may have taken a long time, and tokens and roles can change meanwhile.
        guard tokens.isValid(agent) else { return .unauthorized }
        guard accounts(of: agent).contains(account) else { return .notFound }
        let value: JSONValue
        do throws(JSONReader.Failure) {
            let (read, repeated) = try body.withReadableSpan { span throws(JSONReader.Failure) in try JSONReader.read(span) }
            guard repeated.isEmpty else { throw repeated[0] }
            value = read
        } catch {
            return .problem(400, "invalid_json", "This isn't JSON that PhotonMail reads. The problem is at byte \(error.offset).")
        }
        let command: ReadingCommand
        do { command = try form.command(value) } catch { return .problem(400, "invalid_arguments", error.text) }

        do {
            let id = try handOff.submit(command, key: keys.first, from: agent, to: account)
            return .mail(HTTPStatus(code: 202), json: ["operation": .string(id.description)])
        } catch {
            return .refusal(error)
        }
    }

    // MARK: MCP

    private func answerMCP(_ request: HTTPRequest, from agent: Agent) async throws -> HTTPResponse {
        guard request.hasJSONBody else { return .problem(415, "not_json", "Send application/json.") }
        let headers = MCPHeaders(request)
        let body: ByteBuffer
        do { body = try await request.body.collect(upTo: Self.bodyLimit) }
        catch HTTPRequestBodyError.tooLarge { return .refusal(.commandTooLarge) }
        // The body may have taken a long time. The accounts are looked up below.
        guard tokens.isValid(agent) else { return .unauthorized }

        let message: MCPMessage
        do { message = try MCPMessage.read(body, headers) }
        catch { return .mail(HTTPStatus(code: error.status), json: error.json) }
        guard case .request(let call) = message else { return .mail(HTTPStatus(code: 202)) }

        func answer(_ result: [JSONOutput.Member]) -> HTTPResponse { .mail(json: call.answer(result, server: MCPTool.server)) }
        switch call.method {
        case .initialize: return answer(MCPTool.server.initialized)
        case .discover: return answer(MCPTool.server.discovered)
        case .ping: return answer([])
        case .listTools:
            let tools = JSONOutput.Member("tools", .array(MCPTool.allCases.map(\.json)))
            return answer([tools] + (call.version == .current ? MCPServer.cacheable : []))
        case .callTool(let name, let arguments):
            guard let tool = MCPTool(name: name) else { return .mail(json: call.unknownTool.json) }
            switch tool {
            case .listAccounts:
                do { _ = try Arguments(arguments, []) } catch { return answer(MailOutcome.toolProblem(error.text)) }
                return answer([
                    .init("content", [["type": "text", "text": .encoded(accountList(of: agent))]]), .init("isError", .boolean(false)),
                ])
            case .command(let form):
                let account: AccountID
                let command: ReadingCommand
                let key: String?
                do throws(ArgumentProblem) {
                    let (name, givenKey, rest) = try MCPTool.split(arguments, for: form)
                    guard let found = self.account(name, of: agent) else {
                        // It depends on the agent alone, so it doesn't tell whether there is such an account.
                        let names = accounts(of: agent).map { ShownText.shortened($0.name) }.joined(separator: ", ")
                        throw ArgumentProblem(text: "You can't use an account with this name. You can use: \(names.isEmpty ? "none" : names).")
                    }
                    (account, command, key) = (found, try form.command(rest), givenKey)
                } catch {
                    return answer(MailOutcome.toolProblem(error.text))
                }
                do {
                    let stream = try handOff.follow(command, key: key, from: agent, to: account)
                    return .mail(result: stream, of: call, isChange: !command.isRead, clock: clock, heartbeat: heartbeat)
                } catch {
                    return answer(MailOutcome.toolProblem(error.textForModel))
                }
            }
        }
    }
}

extension HandOffRefusal {
    fileprivate var textForModel: String {
        switch self {
        case .full, .closed: "PhotonMail can't take this now. Try again in a moment."
        case .agentLimit: "You have too many commands waiting. Try again when some are done."
        case .commandTooLarge: "This command is too large."
        case .invalidKey: "\"idempotencyKey\" must have 1 to 256 bytes."
        case .unknownAccount: "PhotonMail can't do this."
        }
    }
}

/// Everything below the configured path. docs/openapi.json describes it, and a test compares the two.
enum Route: String, CaseIterable {
    /// 200 if commands are accepted, otherwise 503.
    case status = "/status"
    case accounts = "/accounts"
    case command = "/accounts/{account}/commands/{command}"
    case events = "/accounts/{account}/events"
    case operation = "/accounts/{account}/operations/{operation}"
    case content = "/accounts/{account}/operations/{operation}/content"
    case mcp = "/mcp"

    var method: HTTPMethod {
        switch self {
        case .command, .mcp: .post
        case .status, .accounts, .events, .operation, .content: .get
        }
    }

    /// The route for `path`, and what is in the places of its names in braces, as it was sent.
    static func find(_ path: Substring) -> (Route, [Substring])? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        for route in allCases {
            let pattern = route.rawValue.split(separator: "/", omittingEmptySubsequences: false)
            guard pattern.count == parts.count else { continue }
            var values: [Substring] = []
            let matches = zip(pattern, parts).allSatisfy { expected, part in
                guard expected.hasPrefix("{") else { return part.utf8.elementsEqual(expected.utf8) }
                values.append(part)
                return !part.isEmpty
            }
            if matches { return (route, values) }
        }
        return nil
    }

    /// The bytes that a part of a path stands for, or `nil` if it isn't encoded properly.
    static func decoded(_ part: Substring) -> [UInt8]? {
        var bytes: [UInt8] = []
        var rest = part.utf8[...]
        func digit(_ byte: UInt8) -> UInt8? {
            switch byte {
            case 0x30...0x39: byte - 0x30
            case 0x41...0x46, 0x61...0x66: (byte | 0x20) - 0x57
            default: nil
            }
        }
        while let byte = rest.popFirst() {
            guard byte == 0x25 else {
                bytes.append(byte)
                continue
            }
            guard let high = rest.popFirst().flatMap(digit), let low = rest.popFirst().flatMap(digit) else { return nil }
            bytes.append(high << 4 | low)
        }
        return bytes
    }
}

extension HTTPRequest {
    /// - Parameter name: in lower case.
    fileprivate func values(of name: String) -> [String] {
        (0..<headers.count).filter { headers.nameString(at: $0).lowercased() == name }.map { headers.valueString(at: $0) }
    }

    /// Whether it says once that its body is JSON. Web pages can't send that without asking first.
    fileprivate var hasJSONBody: Bool {
        let types = values(of: "content-type")
        guard types.count == 1 else { return false }
        let type = types[0].prefix { $0 != ";" }.lowercased()
        return type.split(separator: " ") == ["application/json"]
    }
}
