import AgentInterface
import HTTP1
import HTTPCore
import HTTPServer
import NetworkTransport
import PhotonMail
import Synchronization

struct Hello: HTTPHandler {
    func handle(_ request: HTTPRequest, context: RequestContext) async throws -> HTTPResponse {
        HTTPResponse(body: .bytes(ByteBuffer("hello")))
    }
}

/// Answers at once, so that what is measured is the way there and back.
struct InstantWorker: MailWorker {
    func perform(_ command: ReadingCommand, as id: OperationID, for agent: Agent) async throws(MailWorkError) -> ReadingReply {
        throw .refused("Nothing here.")
    }
}

enum ServerBench {
    /// The middleware's cost for a request that isn't PhotonMail's, without a network.
    static func middleware() async throws {
        print("\n### A request that isn't PhotonMail's, handled in memory\n")
        printMeasureHeader()
        let mail = try PhotonMail()
        for path in ["/index.html", "/mailbox"] {
            let storage = HTTPRequestStorage(bufferCapacity: 256, fieldCapacity: 4)
            storage.buffer.append(contentsOf: Array(path.utf8))
            let view = ByteView(offset: 0, length: storage.buffer.writerIndex)
            let request = HTTPRequest(method: .get, path: view, headers: storage.fieldsView)
            let context = RequestContext()
            try await measure("`\(path)`, handler alone") { blackHole(try await Hello().handle(request, context: context)) }
            try await measure("`\(path)`, with PhotonMail before it") {
                blackHole(try await mail.handle(request, context: context, next: Hello()))
            }
        }
    }

    // MARK: Over loopback

    struct Load {
        var name: String
        var request: String
        var status: String
    }

    private static let token = AgentToken.random()
    private static let authorization = "Authorization: Bearer \(token.reveal())\r\n"

    static let elsewhere = Load(name: "`GET /`, not PhotonMail's", request: "GET / HTTP/1.1\r\nHost: localhost\r\n", status: "200")
    static let status = Load(
        name: "`GET /mail/status`, result store lock", request: "GET /mail/status HTTP/1.1\r\nHost: localhost\r\n\(authorization)", status: "200")
    static let submit = Load(
        name: "`POST …/list_folders`, both locks",
        request: "POST /mail/accounts/bench/commands/list_folders HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\n"
            + "Content-Length: 2\r\n\(authorization)",
        status: "202")

    /// The two locks at the hand-off, with many connections at once.
    static func contention() async throws {
        print("\n### Many connections at once, over loopback\n")
        printLoadHeader()
        try await withServer { port in
            for connections in [16, 64] {
                for load in [elsewhere, status, submit] {
                    try await run(load, port: port, connections: connections, requests: 40_000, keepsAlive: true)
                }
                // Few, because each closed connection keeps a port busy for a while.
                for load in [elsewhere, status, submit] {
                    try await run(load, port: port, connections: connections, requests: 1500, keepsAlive: false)
                }
            }
        }
    }

    /// Whether mail work on Swift's threads slows down requests on PhotonHTTP's.
    static func together() async throws {
        print("\n### Requests while mail is being parsed\n")
        print("Each parsing task keeps one core busy for as long as the requests take.\n")
        printLoadHeader()
        let header = ByteBuffer(bytes: Array(ParseBench.header.utf8))
        try await withServer { port in
            for tasks in [0, 1, System.cores] {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    for _ in 0..<tasks {
                        group.addTask {
                            while !Task.isCancelled {
                                for _ in 0..<100 { blackHole(try ParseBench.parse(header)) }
                                await Task.yield()
                            }
                        }
                    }
                    var load = elsewhere
                    load.name += ", \(tasks) parsing"
                    try await run(load, port: port, connections: 16, requests: 40_000, keepsAlive: true)
                    group.cancelAll()
                }
            }
        }
    }

    private static func withServer(_ body: (UInt16) async throws -> Void) async throws {
        // Every request comes from the one agent there is, so its limits mustn't refuse any.
        var limits = HandOffLimits()
        (limits.places, limits.placesPerAgent) = (100_001, 100_000)
        var random = SystemRandomNumberGenerator()
        guard let secret = OperationSecret((0..<32).map { _ in random.next() as UInt8 }) else { return }
        let tokens = TokenRegistry()
        try tokens.add(StoredToken(agent: Agent(id: AgentID("bench"), tokenID: "bench"), hash: token.hash))
        let account = AccountID("bench")
        let handOff = MailHandOff(
            workers: [account: InstantWorker()], secret: secret, limits: limits, clock: ContinuousClock(),
            isTokenValid: { tokens.isValid($0) })
        let mail = try PhotonMail(service: MailService(handOff: handOff, tokens: tokens, clock: ContinuousClock()) { _ in [account] })
        let server = Server(listeners: [try BSDSocketListener()], protocols: [HTTP1()]) {
            mail
            Hello()
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await server.run() }
            defer { group.cancelAll() }
            guard let port = try await server.waitUntilRunning().first?.port else { return }
            while !handOff.isOpen { await Task.yield() }
            try await body(port)
            server.requestShutdown()
            try await group.waitForAll()
        }
    }

    private static func printLoadHeader() {
        print("| Request | Connections | Requests/s | Median µs | p99 µs | CPU µs/request | Threads |\n|---|---|---:|---:|---:|---:|---:|")
    }

    struct UnexpectedResponse: Error { let text: String }

    private static func run(_ load: Load, port: UInt16, connections: Int, requests: Int, keepsAlive: Bool) async throws {
        let ending = (keepsAlive ? "" : "Connection: close\r\n") + "\r\n" + (load.request.hasPrefix("POST") ? "{}" : "")
        let request = ByteBuffer(bytes: Array((load.request + ending).utf8))
        let clock = ContinuousClock()
        let each = requests / connections
        let threads = Atomic<Int>(0)
        let cpu = System.processorTime
        let start = clock.now
        var times = try await withThrowingTaskGroup(of: [Double].self) { group in
            for _ in 0..<connections {
                group.addTask {
                    var times: [Double] = []
                    times.reserveCapacity(each)
                    var transport = try await BSDSocketTransport.connect(host: "127.0.0.1", port: port)
                    // Every response to the same request has the same length.
                    var length = 0
                    var buffer = ByteBuffer(capacity: 1024)
                    for index in 0..<each {
                        let start = clock.now
                        if !keepsAlive, index > 0 { transport = try await BSDSocketTransport.connect(host: "127.0.0.1", port: port) }
                        try await transport.send(request, endOfStream: false)
                        buffer.clear()
                        while length == 0 || buffer.readableBytes < length {
                            guard try await transport.receive(into: &buffer, maxLength: 1024) > 0 else { break }
                            if length == 0 { length = responseLength(buffer.readableView.string(in: buffer)) }
                        }
                        if index == 0 || buffer.readableBytes != length {
                            let text = buffer.readableView.string(in: buffer)
                            guard text.hasPrefix("HTTP/1.1 \(load.status) ") else { throw UnexpectedResponse(text: text) }
                        }
                        if !keepsAlive { await transport.close(.normal) }
                        times.append((clock.now - start).nanoseconds / 1000)
                    }
                    threads.max(System.threadCount ?? 0, ordering: .relaxed)
                    if keepsAlive { await transport.close(.normal) }
                    return times
                }
            }
            return try await group.reduce(into: []) { $0 += $1 }
        }
        let elapsed = (clock.now - start).nanoseconds / 1e9
        let processor = (System.processorTime - cpu).nanoseconds / 1000 / Double(times.count)
        times.sort()
        print("| \(load.name) | \(connections), \(keepsAlive ? "kept" : "closed") | \(decimal(Double(times.count) / elapsed, 0)) "
            + "| \(decimal(percentile(times, 50))) | \(decimal(percentile(times, 99))) | \(decimal(processor)) "
            + "| \(threads.load(ordering: .relaxed)) |")
    }

    /// The length of the first response in `text`, or 0 if its head isn't complete.
    private static func responseLength(_ text: String) -> Int {
        // CR LF is one Character, so count bytes.
        let bytes = Array(text.utf8)
        guard let end = (0..<max(0, bytes.count - 3)).first(where: { bytes[$0..<$0 + 4].elementsEqual([13, 10, 13, 10]) }) else { return 0 }
        let head = String(decoding: bytes[..<end], as: UTF8.self).lowercased()
        let line = head.split(separator: "\r\n").first { $0.hasPrefix("content-length:") }
        return end + 4 + (line.flatMap { Int($0.dropFirst(15).filter(\.isNumber)) } ?? 0)
    }
}
