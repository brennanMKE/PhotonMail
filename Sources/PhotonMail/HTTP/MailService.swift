package import AgentInterface
import HTTPCore

/// Answers the requests that are PhotonMail's, and runs the mail system.
///
/// | Request, below the configured path | Answer |
/// |---|---|
/// | `GET /status` | 200 if commands are accepted, otherwise 503 |
/// | `POST /test`, with text and an optional `Idempotency-Key` | 202 and an operation ID |
/// | `GET /events` | The agent's events, as Server-Sent Events |
/// | `GET /operations/<id>` | The outcome, or 404 |
///
/// Without a valid token, each of these and every other path gets the same 401.
///
/// No request waits for mail work: it only talks to the ``MailHandOff``.
package struct MailService<Worker: MailWorker, C: Clock>: Sendable
where C.Duration == Duration, Worker.Command == TestCommand, Worker.Reply == TestReply {
    /// Largest body of a test command.
    static var bodyLimit: Int { 16 * 1024 }

    package let handOff: MailHandOff<Worker, C>
    private let tokens: TokenRegistry
    private let clock: C
    private let heartbeat: Duration

    /// - Parameters:
    ///   - tokens: The same ones that `handOff` checks again.
    ///   - heartbeat: How often an event stream sends a comment. Without them, a stream that has
    ///     nothing to say wouldn't notice that its client is gone.
    package init(handOff: MailHandOff<Worker, C>, tokens: TokenRegistry, clock: C, heartbeat: Duration = .seconds(15)) {
        self.handOff = handOff
        self.tokens = tokens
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

    private enum Route {
        case status, test, events
        case operation(OperationID)
        case unknown
    }

    /// Answers a request whose path is PhotonMail's for its first `prefix` bytes.
    func answer(_ request: HTTPRequest, below prefix: Int) async throws -> HTTPResponse {
        // Before anything looks at the path, method or body.
        guard let agent = tokens.agent(for: request) else { return .unauthorized }
        let route = route(request, below: prefix)
        let allowed: HTTPMethod = if case .test = route { .post } else { .get }
        if case .unknown = route { return .mail(.notFound) }
        guard request.method == allowed else {
            var response = HTTPResponse.mail(HTTPStatus(code: 405))
            response.headers.append(.allow, allowed == .post ? "POST" : "GET")
            return response
        }

        switch route {
        case .status:
            return handOff.isOpen ? .mail(.ok, #"{"status":"ok"}"#) : .refusal(.closed)
        case .test:
            return try await submit(request, from: agent)
        case .events:
            do { return .mail(events: try handOff.openStream(for: agent, on: .test), clock: clock, heartbeat: heartbeat) }
            catch { return .refusal(error) }
        case .operation(let id):
            guard let outcome = handOff.result(of: id, for: agent, in: .test) else { return .mail(.notFound) }
            return .mail(.ok, outcome.json(for: id))
        case .unknown:
            return .mail(.notFound)
        }
    }

    private func route(_ request: HTTPRequest, below prefix: Int) -> Route {
        let path = request.string(of: request.path).utf8.dropFirst(prefix)
        switch Substring(path) {
        case "/status": return .status
        case "/test": return .test
        case "/events": return .events
        case let other:
            let operations = "/operations/"
            guard other.hasPrefix(operations), let id = OperationID(other.dropFirst(operations.count)) else { return .unknown }
            return .operation(id)
        }
    }

    private func submit(_ request: HTTPRequest, from agent: Agent) async throws -> HTTPResponse {
        // First, so a full or closed mail system costs no body.
        guard handOff.isOpen else { return .refusal(.closed) }
        var keys: [String] = []
        for index in 0..<request.headers.count where request.headers.nameString(at: index).lowercased() == "idempotency-key" {
            keys.append(request.headers.valueString(at: index))
        }
        guard keys.count <= 1 else { return .refusal(.invalidKey) }

        let body: ByteBuffer
        do { body = try await request.body.collect(upTo: Self.bodyLimit) }
        catch HTTPRequestBodyError.tooLarge { return .refusal(.commandTooLarge) }
        guard let text = body.withReadableSpan({ span in
            String(validating: span.indices.map { span[$0] }, as: UTF8.self)
        }) else { return .mail(HTTPStatus(code: 400), #"{"error":"not_utf8"}"#) }

        do {
            let id = try handOff.submit(TestCommand(text: text), key: keys.first, from: agent, to: .test)
            return .mail(HTTPStatus(code: 202), #"{"operation":"\#(id)"}"#)
        } catch {
            return .refusal(error)
        }
    }
}
