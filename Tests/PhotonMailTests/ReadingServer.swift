import AgentInterface
import AuditLog
import Foundation
import HTTP1
import HTTPCore
import HTTPServer
import HTTPTestSupport
import IMAP
import MailCore
import MailTestSupport
import MailTransport
@testable import Outbox
import Policy
import Testing
@testable import PhotonMail

/// A response, with its body put together again.
struct Response: Equatable {
    var status: Int
    /// In lower case, without the date.
    var headers: [String: String]
    var body: [UInt8]

    init(_ bytes: [UInt8]) throws {
        let end = try #require(bytes.firstRange(of: Array("\r\n\r\n".utf8)), "no head: \(String(decoding: bytes, as: UTF8.self))")
        let lines = String(decoding: bytes[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        status = try #require(Int(lines[0].split(separator: " ")[1]))
        headers = [:]
        for line in lines.dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1)
            headers[parts[0].lowercased()] = parts[1].trimmingCharacters(in: .whitespaces)
        }
        headers["date"] = nil
        body = Array(bytes[end.upperBound...])
        if headers["transfer-encoding"] == "chunked" { body = try Self.joined(body[...]) }
    }

    private static func joined(_ chunks: ArraySlice<UInt8>) throws -> [UInt8] {
        var (rest, body) = (chunks, [UInt8]())
        while true {
            let end = try #require(rest.firstRange(of: [13, 10]), "a chunk is missing")
            let size = try #require(Int(String(decoding: rest[..<end.lowerBound], as: UTF8.self), radix: 16))
            if size == 0 { return body }
            body += rest[end.upperBound..<end.upperBound + size]
            rest = rest[(end.upperBound + size + 2)...]
        }
    }

    var text: String { String(decoding: body, as: UTF8.self) }
    func json() throws -> [String: Any] { try #require(try JSONSerialization.jsonObject(with: Data(body)) as? [String: Any], "\(text.prefix(200))") }

    /// The data of the only event, which must have this name.
    func event(_ name: String) throws -> [UInt8] {
        let start = Array("event: \(name)\ndata: ".utf8)
        try #require(body.starts(with: start) && body.suffix(2) == [10, 10] && !body.dropFirst(start.count).dropLast(2).contains(10), "\(text.prefix(200))")
        return Array(body.dropFirst(start.count).dropLast(2))
    }
}

/// PhotonMail as it is put together for real, with accounts `work` and `home` in a fake mail server and
/// a real audit log. `alice` has a role for `work`.
struct ReadingServer: Sendable {
    static let search = "/mail/accounts/work/commands/search_messages"

    let mailbox: FakeMailbox
    let clock = ManualClock()
    let roles: ReadingFixture.Roles
    let service: MailService<TestReadingWorker, ManualClock>
    let background: MailBackground
    let tokens = TokenRegistry()
    /// The header with alice's token.
    let authorization: String
    let logFolder: String
    let listener = InMemoryListener()
    let server: Server<InMemoryListener, MailServer.MiddlewareHandler>

    /// - Parameter sending: `nil` if the accounts can't send. The ledger must be there then.
    private init(_ mailbox: FakeMailbox, _ role: Role?, _ logFolder: String, _ sending: SendingWorld?, now: Int64) async throws {
        (self.mailbox, self.logFolder) = (mailbox, logFolder)
        roles = ReadingFixture.Roles(role.map { [alice.id: $0] } ?? [:])
        authorization = try Self.issue(tokens, to: alice)
        let sender = try OutgoingMailbox(address: "ann@example.com")
        let open = { [clock] in
            MailAccount(
                mailbox: IMAP.Mailbox(connector: mailbox, clock: clock) { try Credentials(user: "ann@example.com", password: "secret") }, sender: sender,
                sending: sending?.account)
        }
        let (mail, service, background) = try await PhotonMail.serving(
            [try AccountName("work"): open(), try AccountName("home"): open()], log: AuditLog(folder: logFolder),
            ledger: sending.map { _ in SendLedger(folder: logFolder + "/ledger") }, tokens: tokens, clock: clock,
            sending: sending?.settings ?? SendingSettings(), now: { now }
        ) { [roles] agent, account in roles[agent].flatMap { $0.account == account ? $0 : nil } }
        (self.service, self.background) = (service, background)
        server = Server(listeners: [listener], protocols: [HTTP1.withoutTimeouts], handler: MailServer.MiddlewareHandler(mail: mail))
    }

    private static func issue(_ tokens: TokenRegistry, to agent: Agent) throws -> String {
        let token = AgentToken.random()
        try tokens.add(StoredToken(agent: agent, hash: token.hash))
        return "Authorization: Bearer \(token.reveal())"
    }
    func issueToken(to agent: Agent) throws -> String { try Self.issue(tokens, to: agent) }

    /// - Parameters:
    ///   - folder: used and left as it is, for a program that starts again. Without it, there is a new one, with a ledger.
    ///   - stopping: called while the server shuts down.
    static func run(
        _ folders: [String: [FakeMail]], role: Role?, sending: SendingWorld? = nil, in folder: String? = nil, now: Int64 = testNow,
        stopping: (ReadingServer) async throws -> Void = { _ in },
        _ body: (ReadingServer) async throws -> Void
    ) async throws {
        let path = try folder ?? makeFolder()
        defer { if folder == nil { try? FileManager.default.removeItem(atPath: path) } }
        let mailbox = FakeMailbox(folders)
        if sending != nil, folder == nil { try await makeLedger(in: path) }
        let mail = try await ReadingServer(mailbox, role, path, sending, now: now)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { await mailbox.run() }
            if let sending { group.addTask { await sending.server.run() } }
            defer {
                mailbox.stop()
                sending?.server.stop()
            }
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await mail.background.run { try await mail.server.run() } }
                defer { group.cancelAll() }
                _ = try await mail.server.waitUntilRunning()
                while !mail.service.handOff.isOpen { await Task.yield() }
                try await body(mail)
                mail.server.requestShutdown()
                try await stopping(mail)
                try await group.waitForAll()
            }
        }
    }

    static func makeFolder() throws -> String {
        let path = FileManager.default.temporaryDirectory.path + "/http-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return path
    }

    /// Plays the owner's setup.
    static func makeLedger(in path: String) async throws {
        try FileManager.default.createDirectory(atPath: path + "/ledger", withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try await SendLedger.create(folder: path + "/ledger")
    }

    /// The audit log so far.
    func auditLines() throws -> [[String: Any]] {
        guard let data = FileManager.default.contents(atPath: logFolder + "/audit.jsonl") else { return [] }
        return try data.split(separator: 0x0A).map { try #require(try JSONSerialization.jsonObject(with: $0) as? [String: Any]) }
    }
    /// As "action result reason".
    func auditSteps() throws -> [String] {
        try auditLines().map { line in ["action", "result", "reason"].compactMap { line[$0] as? String }.joined(separator: " ") }
    }

    func connect() async -> TestClient { await TestClient(listener) }

    func request(
        _ method: String, _ path: String, headers: [String] = [], body: String? = nil, as authorization: String? = nil
    ) async throws -> Response {
        let client = await connect()
        try await client.send(method, path, headers: headers + [authorization ?? self.authorization, "Connection: close"], body: body)
        var bytes = ByteBuffer()
        while try await client.transport.receive(into: &bytes, maxLength: 65_536) > 0 {}
        return try Response(bytes.withReadableSpan { span in span.indices.map { span[$0] } })
    }

    // MARK: REST

    /// An event stream that is open.
    func openEvents(as authorization: String? = nil) async throws -> TestClient {
        let client = await connect()
        try await client.send("GET", "/mail/accounts/work/events", headers: [authorization ?? self.authorization])
        _ = try await client.read { $0.contains("event: opened") }
        return client
    }

    /// Sends a command and asks for its outcome until it is there. Returns the ID and the last response.
    func command(
        _ name: String, _ arguments: String = "{}", headers: [String] = [], as authorization: String? = nil
    ) async throws -> (id: String, outcome: Response) {
        let accepted = try await request(
            "POST", "/mail/accounts/work/commands/\(name)", headers: [MailServer.json] + headers, body: arguments, as: authorization)
        try #require(accepted.status == 202, "\(accepted.text)")
        let id = try #require(try accepted.json()["operation"] as? String)
        while true {
            let outcome = try await request("GET", "/mail/accounts/work/operations/\(id)", as: authorization)
            if outcome.status != 404 { return (id, outcome) }
        }
    }

    // MARK: MCP

    static func mcpHeaders(_ method: String, tool: String? = nil) -> [String] {
        [MailServer.json, "Accept: application/json, text/event-stream", "MCP-Protocol-Version: 2026-07-28", "Mcp-Method: \(method)"]
            + (tool.map { ["Mcp-Name: \($0)"] } ?? [])
    }

    static func mcpBody(_ method: String, _ params: String = "") -> String {
        let meta = #"{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}"#
        return #"{"jsonrpc":"2.0","id":1,"method":"\#(method)","params":{"_meta":\#(meta)\#(params)}}"#
    }

    func mcp(_ method: String, _ params: String = "", tool: String? = nil, as authorization: String? = nil) async throws -> Response {
        try await request(
            "POST", "/mail/mcp", headers: Self.mcpHeaders(method, tool: tool), body: Self.mcpBody(method, params), as: authorization)
    }

    static func callParams(_ tool: String, _ arguments: String) -> String { #","name":"\#(tool)","arguments":\#(arguments)"# }

    /// The whole response to a call.
    func call(_ tool: String, _ arguments: String, as authorization: String? = nil) async throws -> Response {
        try await mcp("tools/call", Self.callParams(tool, arguments), tool: tool, as: authorization)
    }

    /// What the model gets from a response to a call, in either form.
    static func toolResult(_ response: Response) throws -> (isError: Bool, content: [[String: Any]]) {
        let data = response.headers["content-type"] == "text/event-stream" ? try response.event("message") : response.body
        let message = try #require(try JSONSerialization.jsonObject(with: Data(data)) as? [String: Any])
        let result = try #require(message["result"] as? [String: Any], "\(message)")
        return (try #require(result["isError"] as? Bool), try #require(result["content"] as? [[String: Any]]))
    }
}

/// The JSON in the text of a tool's result.
func toolText(_ response: Response) throws -> String {
    try #require(try ReadingServer.toolResult(response).content.first?["text"] as? String)
}
