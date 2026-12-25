import AgentInterface
import HTTP1
import HTTPCore
import HTTPServer
import HTTPTestSupport
import MailTestSupport
import Synchronization
import Testing
@testable import PhotonMail

/// Answers a search with the name of its folder, "stall" only after ``release()``, and "large" with 600 KB.
final class StallingWorker: MailWorker {
    private let gate = BoundedAsyncQueue<Void>(capacity: 1)
    func release() { _ = gate.trySend(()) }

    /// The folders of the searches that were cancelled while they stalled.
    let stopped = Mutex<Int>(0)
    let performed = Mutex<Int>(0)

    func perform(_ command: ReadingCommand, as id: OperationID, for agent: Agent) async throws(MailWorkError) -> ReadingReply {
        performed.withLock { $0 += 1 }
        guard case .search(let request) = command else { throw .refused("only searches") }
        if request.folder.description == "stall" {
            _ = await gate.next()
            if Task.isCancelled { stopped.withLock { $0 += 1 } }
        }
        if request.folder.description == "fail" { throw .failed("line 1\n\"quoted\"") }
        let count = request.folder.description == "large" ? 1000 : 1
        let name = count == 1 ? request.folder : folder(String(repeating: "x", count: 600))
        return .folders(FolderList(folders: Array(repeating: FolderEntry(name: name, use: nil), count: count), omitted: 0))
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

extension HTTP1 {
    /// For servers in memory. PhotonHTTP measures with real time, so on a slow machine it would close the connection of a test that
    /// connects first and sends later: after 5 seconds without a byte.
    static let withoutTimeouts = HTTP1(configuration: HTTP1Configuration(timeouts: HTTP1Timeouts(header: nil, idle: nil, body: nil, send: nil)))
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
        handOff = MailHandOff(workers: [work: worker, home: worker], secret: secret, limits: limits, clock: clock,
            isTokenValid: { [tokens] in tokens.isValid($0) })
        // Only `tester` has a role for `home`.
        service = MailService(handOff: handOff, tokens: tokens, clock: clock) { $0 == AgentID("tester") ? [home, work] : [work] }
        authorization = try Self.issue(tokens, to: "tester", id: "t1")
        var configuration = PhotonMail.Configuration()
        configuration.access = access
        let mail = try PhotonMail(configuration: configuration, service: service)
        server = Server(listeners: [listener], protocols: [HTTP1.withoutTimeouts], handler: MiddlewareHandler(mail: mail))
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
            while !mail.handOff.isOpen { try await pause() }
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
        try await client.send("GET", "/mail/accounts/work/events", headers: [authorization ?? self.authorization])
        let head = try await client.read { $0.contains("event: opened\ndata: {}\n\n") }
        #expect(head.hasPrefix("HTTP/1.1 200 "))
        #expect(head.lowercased().contains("content-type: text/event-stream\r\n"))
        return client
    }

    static let search = "/mail/accounts/work/commands/search_messages"
    static let json = "Content-Type: application/json"

    /// Sends a search in the folder and returns the whole response.
    func search(_ folder: String, headers: [String] = [], as authorization: String? = nil) async throws -> String {
        try await request("POST", Self.search, headers: [Self.json] + headers, body: #"{"folder":"\#(folder)"}"#, as: authorization)
    }

    /// Sends a search in the folder and returns its operation ID.
    func submit(_ folder: String, headers: [String] = [], as authorization: String? = nil) async throws -> String {
        let response = try await search(folder, headers: headers, as: authorization)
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
            #expect(try await mail.request("GET", "/mail/accounts/work/operations/\(id)").hasPrefix("HTTP/1.1 404 "))
            mail.worker.release()
            let json = #"{"operation":"\#(id)","outcome":"done","result":{"folders":[{"name":"stall"}],"omitted":0}}"#
            _ = try await events.read { $0.contains("event: finished\ndata: \(json)\n\n") }
            #expect(try await mail.request("GET", "/mail/accounts/work/operations/\(id)").hasSuffix("\r\n\r\n" + json))
        }
    }

    @Test func textCannotBreakOutOfItsEvent() async throws {
        try await MailServer.run { mail in
            let events = try await mail.openEvents()
            _ = try await mail.submit(#"a\"\\\u202e\u00e9"#)
            let done = try await events.read { $0.contains("}\n\n") }
            #expect(done.contains(#""name":"a\"\\\u202eé"}"#))
            _ = try await mail.submit("fail")
            let failed = try await events.read { $0.contains("}\n\n") }
            #expect(failed.contains(#""outcome":"failed","detail":"line 1\n\"quoted\""}"#))
        }
    }

    @Test func sameKeyGivesTheSameOperation() async throws {
        try await MailServer.run { mail in
            let first = try await mail.submit("x", headers: ["Idempotency-Key: k"])
            #expect(try await mail.submit("x", headers: ["idempotency-key: k"]) == first)
            #expect(try await mail.submit("x") != first)
            let two = try await mail.search("x", headers: ["Idempotency-Key: a", "Idempotency-Key: b"])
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
        ("GET", "/mail/status/", 404), ("GET", "/mail/../x", 404), ("GET", "/mail/accounts/work/operations/", 404),
        ("GET", "/mail/accounts/work/operations/\(String(repeating: "0", count: 64))", 404),
        ("GET", "/mail/status?x", 200), ("POST", "/mail/status", 405), ("HEAD", "/mail/accounts/work/events", 405),
        ("GET", "/mail/accounts/work/commands/list_folders", 405), ("GET", "/mail/accounts/nobody/commands/list_folders", 405),
        ("GET", "/mail/accounts", 200), ("GET", "/mail/accounts/", 404), ("GET", "/mail/accounts//events", 404), ("GET", "/mail/accounts/work", 404),
        ("GET", "/mail/accounts/%/events", 404), ("GET", "/mail/accounts/wor%6B%/events", 404), ("GET", "/mail/accounts/%ff/events", 404),
        ("GET", "/mail/mcp", 405), ("DELETE", "/mail/mcp", 405),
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
            let start = #"{"folder":"INBOX"}"#
            func send(_ length: Int) async throws -> String {
                let body = start + String(repeating: " ", count: length - start.utf8.count)
                return try await mail.request("POST", MailServer.search, headers: [MailServer.json], body: body)
            }
            let largest = try await send(limit)
            #expect(largest.hasPrefix("HTTP/1.1 202 "))
            let tooLarge = try await send(limit + 1)
            #expect(tooLarge.hasPrefix("HTTP/1.1 413 "))

            let client = await mail.connect()
            let head = "POST \(MailServer.search) HTTP/1.1\r\nHost: localhost\r\n\(mail.authorization)\r\n\(MailServer.json)\r\n"
                + "Content-Length: 1\r\nConnection: close\r\n\r\n"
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
                response = try await mail.search("x")
            }
            #expect(try await mail.search("x").hasPrefix("HTTP/1.1 429 "))
            mail.worker.release()
        }
    }

    // MARK: Lifetime

    /// The component isn't running yet, or has failed.
    @Test func withoutTheMailSystemRequestsGet503AndOthersWork() async throws {
        try await MailServer.run { mail in
            mail.handOff.shutDown()
            for (method, path) in [("GET", "/mail/status"), ("POST", MailServer.search), ("GET", "/mail/accounts/work/events")] {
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
            try notStarted.handOff.submit(ReadingCommand.folders, from: Agent(id: AgentID("a"), tokenID: ""), to: work)
        }
    }

    /// The server allows 10 seconds for open connections, and the test's clock never moves.
    @Test func openStreamsDoNotHoldUpShutdown() async throws {
        var started = ContinuousClock.now
        try await MailServer.run { mail in
            let events = try await mail.openEvents()
            // Not before: on a slow machine, starting takes seconds.
            started = .now
            mail.server.requestShutdown()
            // The last chunk: the stream ended properly instead of being cut off.
            #expect(try await events.read().hasSuffix("0\r\n\r\n"))
        }
        #expect(ContinuousClock.now - started < .seconds(5))
    }

    @Test func heartbeatFindsAClientThatIsGone() async throws {
        try await MailServer.run { mail in
            let events = try await mail.openEvents()
            try await mail.clock.waitForSleeper(within: .seconds(15))
            mail.clock.advance(by: .seconds(15))
            _ = try await events.read { $0.contains(":\n\n") }

            await events.transport.close(.abort)
            while mail.server.openConnectionCount > 0 {
                mail.clock.advance(by: .seconds(15))
                try await pause()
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
