import AgentInterface
import Foundation
import HTTP1
import HTTPCore
import HTTPServer
import HTTPTestSupport
import IMAP
import MailTestSupport
import MailTransport
import OpenIDConnect
@testable import Outbox
import Synchronization
import Testing
@testable import PhotonMail

private struct Connector: MailConnector {
    let open: @Sendable () async throws -> TestConnection.Client
    func connect() async throws -> TestConnection.Client { try await open() }
}

private struct OnePassword: PasswordSource {
    func password(for account: MailConfiguration.Account) async throws(PasswordProblem) -> String { "invented-password" }
}

/// PhotonMail with two people, from ``peopleText``: Ann has the account `work` and the agent `helper`, and Bo has `boat` and `mate`.
/// Ann owns the server. Mail servers and the network are in memory.
final class PeopleWorld: Sendable {
    static let host = "mail.example.com:8443"
    static let origin = "https://" + host
    static let ann = "ann-1", bo = "bo-2"
    static let message = #"{"to":["bob@example.com"],"bcc":["carol@example.org"],"subject":"Boat <b>","text":"Hello <script>alert(1)</script>"}"#

    let folder: String
    let time: TestTime
    let provider: FakeProvider
    let clock = ManualClock()
    let smtp = FakeSubmissionServer()
    let imap = FakeMailbox(["INBOX": []])
    let mail: ConfiguredMail
    let listener = InMemoryListener()
    /// Of `helper` and `mate`.
    let tokens: [String: AgentToken]
    let reports: Lines

    final class Lines: Sendable {
        private let lines = Mutex<[String]>([])
        var all: [String] { lines.withLock { $0 } }
        func add(_ line: String) { lines.withLock { $0.append(line) } }
    }

    /// Seconds since 1970, which tests move.
    final class TestTime: Sendable {
        private let seconds = Mutex(testNow)
        var now: Int64 { seconds.withLock { $0 } }
        func advance(_ count: Int64) { seconds.withLock { $0 += count } }
    }

    static func text(_ folder: String, _ tokens: [String: AgentToken], _ change: (String) -> String = { $0 }) -> String {
        change(peopleText.replacing("/var/lib/photonmail", with: folder)
            .replacing(String(repeating: "a", count: 64), with: tokens["helper"]!.hash.description)
            .replacing(String(repeating: "b", count: 64), with: tokens["mate"]!.hash.description))
    }

    func configuration(_ change: (String) -> String = { $0 }) throws -> MailConfiguration {
        let check = ConfigurationFile.check(Array(Self.text(folder, tokens, change).utf8), isServing: true)
        return try #require(check.configuration, "\(check.problems)")
    }

    private init(
        _ folder: String, _ time: TestTime, _ tokens: [String: AgentToken], _ provider: FakeProvider, _ transport: any ProviderTransport,
        _ change: (String) -> String
    ) async throws {
        (self.folder, self.time, self.tokens, self.provider) = (folder, time, tokens, provider)
        let check = ConfigurationFile.check(Array(Self.text(folder, tokens, change).utf8))
        let configuration = try #require(check.configuration, "\(check.problems)")
        let reports = Lines()
        self.reports = reports
        mail = try await ConfiguredMail.connected(
            configuration, passwords: OnePassword(), clock: clock, now: { time.now }, report: { reports.add($0) }, provider: transport
        ) { [imap, smtp] server in
            Connector { server.port == 465 ? try await smtp.connect() : try await imap.connect() }
        }
    }

    /// - Parameters:
    ///   - folder: of an earlier run, to play a restart. It must have a ledger.
    ///   - change: of the text of the configuration.
    static func run(
        in folder: String? = nil, time: TestTime = TestTime(), tokens: [String: AgentToken]? = nil, transport: (any ProviderTransport)? = nil,
        provider: FakeProvider? = nil, change: (String) -> String = { $0 }, _ body: (PeopleWorld) async throws -> Void
    ) async throws {
        let path = try folder ?? ReadingServer.makeFolder()
        defer { if folder == nil { try? FileManager.default.removeItem(atPath: path) } }
        if folder == nil { try await ReadingServer.makeLedger(in: path) }
        let provider = try provider ?? FakeProvider { time.now }
        let world = try await PeopleWorld(
            path, time, tokens ?? ["helper": .random(), "mate": .random()], provider, transport ?? provider, change)
        let server = Server(listeners: [world.listener], protocols: [HTTP1.withoutTimeouts], handler: MailServer.MiddlewareHandler(mail: world.mail.mail))
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { await world.imap.run() }
            group.addTask { await world.smtp.run() }
            defer {
                world.imap.stop()
                world.smtp.stop()
            }
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { [mail = world.mail] in try await mail.run { try await server.run() } }
                defer { group.cancelAll() }
                _ = try await server.waitUntilRunning()
                while try await world.agent("helper", "GET", "/mail/status").status == 503 { await Task.yield() }
                try await body(world)
                server.requestShutdown()
                try await group.waitForAll()
            }
        }
    }

    // MARK: Requests

    func request(_ method: String, _ target: String, _ headers: [String], body: String? = nil, at other: InMemoryListener? = nil) async throws -> (response: Response, text: String) {
        let client = await TestClient(other ?? listener)
        var lines = ["\(method) \(target) HTTP/1.1", "Connection: close"] + headers
        if let body { lines.append("Content-Length: \(body.utf8.count)") }
        try await client.transport.send(ByteBuffer(bytes: (lines.joined(separator: "\r\n") + "\r\n\r\n" + (body ?? "")).utf8), endOfStream: false)
        var bytes = ByteBuffer()
        while try await client.transport.receive(into: &bytes, maxLength: 65_536) > 0 {}
        let all = bytes.withReadableSpan { span in span.indices.map { span[$0] } }
        return (try Response(all), String(decoding: all, as: UTF8.self))
    }

    func agent(_ name: String, _ method: String, _ path: String, _ headers: [String] = [], body: String? = nil) async throws -> Response {
        try await request(
            method, path, ["Host: \(Self.host)", "Authorization: Bearer \(tokens[name]!.reveal())"] + (body == nil ? [] : [MailServer.json]) + headers,
            body: body
        ).response
    }

    /// Submits a message, and returns the ID of the operation.
    @discardableResult
    func submit(_ message: String = PeopleWorld.message, by agent: String = "helper", in account: String = "work") async throws -> String {
        let accepted = try await self.agent(agent, "POST", "/mail/accounts/\(account)/commands/submit_message", body: message)
        try #require(accepted.status == 202, "\(accepted.text)")
        let id = try #require(try accepted.json()["operation"] as? String)
        while true {
            let outcome = try await self.agent(agent, "GET", "/mail/accounts/\(account)/operations/\(id)")
            if outcome.status == 404 { await Task.yield(); continue }
            try #require(outcome.text.contains("waiting_for_approval"), "\(outcome.text)")
            return id
        }
    }

    /// What the agent is told about its message.
    func state(_ id: String, by agent: String = "helper", in account: String = "work") async throws -> String {
        let accepted = try await self.agent(
            agent, "POST", "/mail/accounts/\(account)/commands/submission_status", body: #"{"submission":"\#(id)"}"#)
        let operation = try #require(try accepted.json()["operation"] as? String, "\(accepted.text)")
        while true {
            let outcome = try await self.agent(agent, "GET", "/mail/accounts/\(account)/operations/\(operation)")
            if outcome.status == 404 { await Task.yield(); continue }
            let list = (try outcome.json()["result"] as? [String: Any])?["submissions"] as? [[String: Any]]
            return try #require(list?.first?["state"] as? String, "\(outcome.text)")
        }
    }

    func browser() -> Browser { Browser(self) }

    /// Somebody who has signed in.
    func browser(of subject: String) async throws -> Browser {
        let browser = browser()
        let page = try await browser.signIn(as: subject)
        try #require(page.status == 200, "\(page.text)")
        return browser
    }

    func auditLines() throws -> [[String: Any]] {
        guard let data = FileManager.default.contents(atPath: folder + "/audit.jsonl") else { return [] }
        return try data.split(separator: 0x0A).map { try #require(try JSONSerialization.jsonObject(with: $0) as? [String: Any]) }
    }

    /// Waits for as many records of this action, and returns them.
    func audit(_ action: String, _ count: Int) async throws -> [[String: Any]] {
        while true {
            let found = try auditLines().filter { $0["action"] as? String == action }
            if found.count >= count { return found }
            await Task.yield()
        }
    }
}

/// A browser: it keeps cookies, follows redirects and says where its forms come from.
final class Browser {
    struct Page {
        let response: Response
        /// With the head, as it came.
        let raw: String
        var status: Int { response.status }
        var text: String { response.text }
        var location: String? { response.headers["location"] }

        /// The values of hidden fields.
        var fields: [(String, String)] {
            text.matches(of: /<input type="hidden" name="([^"]*)" value="([^"]*)">/).map { (String($0.1), String($0.2)) }
        }
        /// The address of the first link that has `part`.
        func link(_ part: String) -> String? {
            text.matches(of: /(?:href|action)="([^"]*)"/).map { String($0.1).replacing("&amp;", with: "&").replacing("&#38;", with: "&") }.first { $0.contains(part) }
        }
    }

    let world: PeopleWorld
    var cookies: [String: String] = [:]
    var host = PeopleWorld.host
    /// Another server than the one of the world.
    var listener: InMemoryListener?

    init(_ world: PeopleWorld) { self.world = world }

    func copy() -> Browser {
        let other = Browser(world)
        (other.cookies, other.listener) = (cookies, listener)
        return other
    }

    private var ownHeaders: [String] {
        ["Host: \(host)", "Accept: text/html", "Sec-Fetch-Mode: navigate"]
            + (cookies.isEmpty ? [] : ["Cookie: " + cookies.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")])
    }

    func send(_ method: String, _ address: String, _ headers: [String] = [], body: String? = nil) async throws -> Page {
        let path = address.hasPrefix(PeopleWorld.origin) ? String(address.dropFirst(PeopleWorld.origin.count)) : address
        let (response, raw) = try await world.request(method, path, ownHeaders + headers, body: body, at: listener)
        for line in raw.components(separatedBy: "\r\n\r\n")[0].components(separatedBy: "\r\n") where line.lowercased().hasPrefix("set-cookie: ") {
            let cookie = line.dropFirst("set-cookie: ".count)
            let pair = cookie.prefix { $0 != ";" }.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            #expect(cookie.contains("; Secure") && cookie.contains("; HttpOnly") && pair[0].hasPrefix("__Host-") && pair[0].hasSuffix("-mail"))
            cookies[pair[0]] = cookie.contains("Max-Age=0") ? nil : pair[1]
        }
        return Page(response: response, raw: raw)
    }

    /// Follows redirects within PhotonMail.
    func get(_ address: String, _ headers: [String] = []) async throws -> Page {
        var page = try await send("GET", address, headers)
        for _ in 0..<5 {
            guard page.status == 303, let next = page.location, next.hasPrefix("/") || next.hasPrefix(PeopleWorld.origin + "/") else { return page }
            page = try await send("GET", next)
        }
        return page
    }

    /// A form of one of PhotonMail's own pages.
    func post(_ address: String, _ fields: [(String, String)] = [], origin: String? = PeopleWorld.origin) async throws -> Page {
        try await send(
            "POST", address, ["Content-Type: application/x-www-form-urlencoded"] + (origin.map { ["Origin: \($0)"] } ?? []), body: Form.encode(fields))
    }

    /// Opens a page, signs in at the provider and comes back.
    func signIn(as subject: String, at path: String = "/mail/people") async throws -> Page {
        let start = try await get(path)
        try #require(start.status == 303, "\(start.raw)")
        return try await get(try world.provider.signIn(subject, at: try #require(start.location)))
    }
}
