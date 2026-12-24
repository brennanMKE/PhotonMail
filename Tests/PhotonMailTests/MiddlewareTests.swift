import AgentInterface
import HTTP1
import HTTPCore
import HTTPServer
import HTTPTestSupport
import MailTestSupport
import Synchronization
import Testing
@testable import PhotonMail

/// Answers a test command with its own text, and "stall" only after ``release()``.
final class StallingWorker: MailWorker {
    private let gate = BoundedAsyncQueue<Void>(capacity: 1)
    func release() { _ = gate.trySend(()) }

    func perform(_ command: TestCommand, as id: OperationID, for agent: Agent) async throws(MailWorkError) -> TestReply {
        if command.text == "stall" { _ = await gate.next() }
        if command.text == "fail" { throw .failed("line 1\n\"quoted\"") }
        return TestReply(text: command.text)
    }
}

/// Says which path reached it.
struct Elsewhere: HTTPHandler {
    func handle(_ request: HTTPRequest, context: RequestContext) async throws -> HTTPResponse {
        HTTPResponse(body: .bytes(ByteBuffer(bytes: "elsewhere \(request.string(of: request.path))".utf8)))
    }
}

extension ConnectionInfo {
    static func from(_ host: String) -> ConnectionInfo {
        ConnectionInfo(
            localAddress: TransportAddress(host: "127.0.0.1", port: 80), remoteAddress: TransportAddress(host: host, port: 50000))
    }
    static let loopback = from("127.0.0.1")
}

/// One HTTP/1.1 connection, read as text.
struct TestClient {
    let transport: InMemoryTransport

    init(_ listener: InMemoryListener, from info: ConnectionInfo = .loopback) async {
        transport = await listener.connect(server: InMemoryTransport.Configuration(info: info))
    }

    func send(_ method: String, _ path: String, headers: [String] = [], body: String? = nil) async throws {
        var lines = ["\(method) \(path) HTTP/1.1", "Host: localhost"] + headers
        if let body { lines.append("Content-Length: \(body.utf8.count)") }
        let text = lines.joined(separator: "\r\n") + "\r\n\r\n" + (body ?? "")
        try await transport.send(ByteBuffer(bytes: text.utf8), endOfStream: false)
    }

    /// Reads until `isEnough`, or until the connection ends.
    func read(until isEnough: (String) -> Bool = { _ in false }) async throws -> String {
        var bytes = ByteBuffer()
        while true {
            let text = bytes.readableView.string(in: bytes)
            if isEnough(text) { return text }
            guard try await transport.receive(into: &bytes, maxLength: 4096) > 0 else { return text }
        }
    }
}

/// A server with PhotonMail in its chain, over an in-memory transport.
struct MailServer {
    let listener = InMemoryListener()
    let clock = ManualClock()
    let worker = StallingWorker()
    let tokens = TokenRegistry()
    let service: MailService<StallingWorker, ManualClock>
    /// What the requests below send, unless told otherwise.
    let authorization: String
    let handOff: MailHandOff<StallingWorker, ManualClock>
    let server: Server<InMemoryListener, MiddlewareHandler>

    /// The chain's type, named so that it can be stored.
    struct MiddlewareHandler: HTTPHandler, ServerComponent {
        let mail: PhotonMail
        func handle(_ request: HTTPRequest, context: RequestContext) async throws -> HTTPResponse {
            try await mail.handle(request, context: context, next: Elsewhere())
        }
        func run(server: ServerHandle) async throws { try await mail.run(server: server) }
    }

    init(limits: HandOffLimits = HandOffLimits(), access: AccessRules = AccessRules()) throws {
        let secret = try #require(OperationSecret(Array(0..<32)))
        handOff = MailHandOff(workers: [.test: worker], secret: secret, limits: limits, clock: clock,
            isTokenValid: { [tokens] in tokens.isValid($0) })
        service = MailService(handOff: handOff, tokens: tokens, clock: clock)
        authorization = try Self.issue(tokens, to: "tester", id: "t1")
        var configuration = PhotonMail.Configuration()
        configuration.access = access
        let mail = try PhotonMail(configuration: configuration, service: service)
        server = Server(listeners: [listener], protocols: [HTTP1()], handler: MiddlewareHandler(mail: mail))
    }

    /// Makes a token and returns the header that carries it.
    private static func issue(_ tokens: TokenRegistry, to agent: String, id: String) throws -> String {
        let token = AgentToken.random()
        try tokens.add(StoredToken(agent: Agent(id: AgentID(agent), tokenID: id), hash: token.hash))
        return "Authorization: Bearer \(token.reveal())"
    }
    func issueToken(to agent: String, id: String) throws -> String { try Self.issue(tokens, to: agent, id: id) }

    /// Runs the server during `body`, then shuts it down and waits for every task to end.
    static func run(
        limits: HandOffLimits = HandOffLimits(), access: AccessRules = AccessRules(),
        _ body: (MailServer) async throws -> Void
    ) async throws {
        let mail = try MailServer(limits: limits, access: access)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await mail.server.run() }
            defer { group.cancelAll() }
            _ = try await mail.server.waitUntilRunning()
            while !mail.handOff.isOpen { await Task.yield() }
            try await body(mail)
            mail.server.requestShutdown()
            try await group.waitForAll()
        }
        #expect(!mail.handOff.isOpen)
        #expect(mail.clock.sleeperCount == 0)
    }

    func connect(from info: ConnectionInfo = .loopback) async -> TestClient { await TestClient(listener, from: info) }

    /// The whole response to one request on its own connection, with a valid token.
    func request(
        _ method: String, _ path: String, headers: [String] = [], body: String? = nil, as authorization: String? = nil
    ) async throws -> String {
        try await requestWithoutToken(method, path, headers: headers + [authorization ?? self.authorization], body: body)
    }

    func requestWithoutToken(_ method: String, _ path: String, headers: [String] = [], body: String? = nil) async throws -> String {
        let client = await connect()
        try await client.send(method, path, headers: headers + ["Connection: close"], body: body)
        return try await client.read()
    }

    /// An open event stream.
    func openEvents(as authorization: String? = nil) async throws -> TestClient {
        let client = await connect()
        try await client.send("GET", "/mail/events", headers: [authorization ?? self.authorization])
        let head = try await client.read { $0.contains("event: opened\ndata: {}\n\n") }
        #expect(head.hasPrefix("HTTP/1.1 200 "))
        #expect(head.lowercased().contains("content-type: text/event-stream\r\n"))
        return client
    }

    /// Sends a test command and returns its operation ID.
    func submit(_ text: String, headers: [String] = [], as authorization: String? = nil) async throws -> String {
        let response = try await request("POST", "/mail/test", headers: headers, body: text, as: authorization)
        #expect(response.hasPrefix("HTTP/1.1 202 "))
        return String(try #require(response.split(separator: "\"").first { $0.count == 64 }))
    }
}

@Suite(.timeLimit(.minutes(1))) struct MiddlewareTests {
    @Test func resultArrivesOnTheEventStream() async throws {
        try await MailServer.run { mail in
            let events = try await mail.openEvents()
            // Accepted while the worker is still busy with it, so the request didn't wait.
            let id = try await mail.submit("stall")
            #expect(try await mail.request("GET", "/mail/operations/\(id)").hasPrefix("HTTP/1.1 404 "))
            mail.worker.release()
            let json = #"{"operation":"\#(id)","outcome":"done","text":"stall"}"#
            _ = try await events.read { $0.contains("event: finished\ndata: \(json)\n\n") }
            #expect(try await mail.request("GET", "/mail/operations/\(id)").hasSuffix("\r\n\r\n" + json))
        }
    }

    @Test func textCannotBreakOutOfItsEvent() async throws {
        try await MailServer.run { mail in
            let events = try await mail.openEvents()
            _ = try await mail.submit("a\n\nevent: opened\r\"\\\u{1}\u{E9}")
            let done = try await events.read { $0.contains("}\n\n") }
            #expect(done.contains(#""text":"a\u000a\u000aevent: opened\u000d\"\\\u0001é"}"#))
            _ = try await mail.submit("fail")
            let failed = try await events.read { $0.contains("}\n\n") }
            #expect(failed.contains(#""outcome":"failed","reason":"line 1\u000a\"quoted\""}"#))
        }
    }

    @Test func sameKeyGivesTheSameOperation() async throws {
        try await MailServer.run { mail in
            let first = try await mail.submit("x", headers: ["Idempotency-Key: k"])
            #expect(try await mail.submit("x", headers: ["idempotency-key: k"]) == first)
            #expect(try await mail.submit("x") != first)
            let two = try await mail.request("POST", "/mail/test", headers: ["Idempotency-Key: a", "Idempotency-Key: b"], body: "x")
            #expect(two.hasPrefix("HTTP/1.1 400 "))
        }
    }

    @Test(arguments: [
        "/", "/mai", "/mailbox/status", "/Mail/status", "//mail/status", "/x/mail/status",
        // These would match only after decoding or normalizing.
        "/%6dail/status", "/x/../mail/status", "/./mail/status", "/mail%2Fstatus", "/mail;x/status",
    ])
    func otherPathsReachTheNextHandlerUnchanged(path: String) async throws {
        try await MailServer.run { mail in
            let response = try await mail.requestWithoutToken("GET", path)
            #expect(response.hasSuffix("elsewhere \(path)"))
        }
    }

    @Test(arguments: [
        ("GET", "/mail", 404), ("GET", "/mail/", 404), ("GET", "/mail/x", 404), ("GET", "/mail/%73tatus", 404),
        ("GET", "/mail/status/", 404), ("GET", "/mail/../x", 404), ("GET", "/mail/operations/", 404),
        ("GET", "/mail/operations/\(String(repeating: "0", count: 64))", 404),
        ("GET", "/mail/status?x", 200), ("POST", "/mail/status", 405), ("GET", "/mail/test", 405), ("HEAD", "/mail/events", 405),
    ])
    func ownPathsAreAlwaysAnsweredHere(method: String, path: String, status: Int) async throws {
        try await MailServer.run { mail in
            let response = try await mail.request(method, path)
            #expect(response.hasPrefix("HTTP/1.1 \(status) "))
            #expect(!response.contains("elsewhere"))
        }
    }

    @Test func statusRevealsNothing() async throws {
        try await MailServer.run { mail in
            let response = try await mail.request("GET", "/mail/status")
            #expect(response.hasSuffix("\r\n\r\n{\"status\":\"ok\"}"))
        }
    }

    @Test func badBodiesAreRefused() async throws {
        try await MailServer.run { mail in
            let limit = MailService<StallingWorker, ManualClock>.bodyLimit
            _ = try await mail.submit(String(repeating: "a", count: limit))
            let large = try await mail.request("POST", "/mail/test", body: String(repeating: "a", count: limit + 1))
            #expect(large.hasPrefix("HTTP/1.1 413 "))

            let client = await mail.connect()
            let head = "POST /mail/test HTTP/1.1\r\nHost: localhost\r\n\(mail.authorization)\r\nContent-Length: 1\r\nConnection: close\r\n\r\n"
            try await client.transport.send(ByteBuffer(bytes: Array(head.utf8) + [0xFF]), endOfStream: false)
            #expect(try await client.read().hasPrefix("HTTP/1.1 400 "))
        }
    }

    @Test func fullQueueIsRefused() async throws {
        var limits = HandOffLimits()
        (limits.places, limits.placesPerAgent) = (2, 1)
        try await MailServer.run(limits: limits) { mail in
            _ = try await mail.submit("stall")
            // It holds the only place until the worker takes it. After that, one more is accepted.
            var response = ""
            while !response.hasPrefix("HTTP/1.1 202 ") {
                response = try await mail.request("POST", "/mail/test", body: "x")
            }
            #expect(try await mail.request("POST", "/mail/test", body: "x").hasPrefix("HTTP/1.1 429 "))
            mail.worker.release()
        }
    }

    // MARK: Lifetime

    /// The component isn't running yet, or has failed.
    @Test func withoutTheMailSystemRequestsGet503AndOthersWork() async throws {
        try await MailServer.run { mail in
            mail.handOff.shutDown()
            for (method, path) in [("GET", "/mail/status"), ("POST", "/mail/test"), ("GET", "/mail/events")] {
                let response = try await mail.request(method, path)
                #expect(response.hasPrefix("HTTP/1.1 503 "))
            }
            let other = try await mail.request("GET", "/other")
            #expect(other.hasSuffix("elsewhere /other"))
            #expect(mail.server.lifecycleState == .running)
        }
        let notStarted = try MailServer()
        #expect(!notStarted.handOff.isOpen)
        #expect(throws: HandOffRefusal.closed) {
            try notStarted.handOff.submit(TestCommand(text: "x"), from: Agent(id: AgentID("a"), tokenID: ""), to: .test)
        }
    }

    /// The server allows 10 seconds for open connections, and the test's clock never moves.
    @Test func openStreamsDoNotHoldUpShutdown() async throws {
        let started = ContinuousClock.now
        try await MailServer.run { mail in
            let events = try await mail.openEvents()
            mail.server.requestShutdown()
            // The last chunk: the stream ended properly instead of being cut off.
            #expect(try await events.read().hasSuffix("0\r\n\r\n"))
        }
        #expect(ContinuousClock.now - started < .seconds(5))
    }

    @Test func heartbeatFindsAClientThatIsGone() async throws {
        try await MailServer.run { mail in
            let events = try await mail.openEvents()
            await mail.clock.waitForSleeper(within: .seconds(15))
            mail.clock.advance(by: .seconds(15))
            _ = try await events.read { $0.contains(":\n\n") }

            await events.transport.close(.abort)
            while mail.server.openConnectionCount > 0 {
                mail.clock.advance(by: .seconds(15))
                await Task.yield()
            }
        }
    }

    /// In the chain only, as the documentation says.
    @Test func serverFindsAndRunsTheMiddleware() async throws {
        let listener = InMemoryListener()
        let (mail, token) = try PhotonMail.trial()
        let server = Server(listeners: [listener], protocols: [HTTP1()]) {
            mail
            Elsewhere()
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await server.run() }
            defer { group.cancelAll() }
            _ = try await server.waitUntilRunning()
            var response = ""
            while !response.hasPrefix("HTTP/1.1 200 ") {
                let client = await TestClient(listener)
                try await client.send("GET", "/mail/status", headers: ["Connection: close", "Authorization: Bearer \(token.reveal())"])
                response = try await client.read()
            }
            server.requestShutdown()
            try await group.waitForAll()
        }
    }

    @Test(arguments: ["", "/", "mail", "/mail/", "//mail", "/a//b", "/a/../b", "/.", "/m%61il", "/a b", "/a?b", "/é"])
    func unclearPathsAreRefused(path: String) {
        var configuration = PhotonMail.Configuration()
        configuration.path = path
        #expect(throws: PhotonMail.ConfigurationError.invalidPath(path)) { try PhotonMail(configuration: configuration) }
    }

    @Test(arguments: ["/mail", "/agents/mail", "/v1.0/my-mail_2"]) func ordinaryPathsAreAccepted(path: String) throws {
        var configuration = PhotonMail.Configuration()
        configuration.path = path
        _ = try PhotonMail(configuration: configuration)
    }
}
