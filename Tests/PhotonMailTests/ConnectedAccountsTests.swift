import AgentInterface
import AuditLog
import Foundation
import HTTP1
import HTTPCore
import HTTPServer
import HTTPTestSupport
import IMAP
import MailTestSupport
import MailTransport
@testable import Outbox
import Synchronization
import Testing
@testable import PhotonMail

/// Invented passwords. Nothing here reads a real one.
private final class FakePasswords: PasswordSource {
    enum Answer: Sendable {
        case password(String)
        case problem(PasswordProblem)
        case hangs
    }

    private let state: Mutex<(answers: [String: Answer], asked: [String])>
    init(_ answers: [String: Answer]) { state = Mutex((answers, [])) }

    /// The accounts it was asked about, in order.
    var asked: [String] { state.withLock { $0.asked } }
    func set(_ answer: Answer, for account: String) { state.withLock { $0.answers[account] = answer } }

    func password(for account: MailConfiguration.Account) async throws(PasswordProblem) -> String {
        let name = account.name.description
        let answer = state.withLock { state in
            state.asked.append(name)
            return state.answers[name]
        }
        switch answer {
        case .password(let password): return password
        case .problem(let problem): throw problem
        case .hangs:
            _ = await BoundedAsyncQueue<Void>(capacity: 1).next()
            throw .unavailable
        case nil: throw .missing
        }
    }
}

/// Texts that came from several tasks.
private final class Texts: Sendable {
    private let texts = Mutex<[String]>([])
    var all: [String] { texts.withLock { $0 } }
    func add(_ text: String) { texts.withLock { $0.append(text) } }
}

private struct FakeConnector: MailConnector {
    let open: @Sendable () async throws -> TestConnection.Client
    func connect() async throws -> TestConnection.Client { try await open() }
}

/// PhotonMail from a configuration, with accounts `work` and `home` that have servers of their own in memory, and
/// the audit log and the ledger in a real folder.
private struct World {
    struct Servers: Sendable {
        let imap = FakeMailbox(["INBOX": [FakeMail(uid: 5, header: "From: bob@example.com\nTo: ann@example.com\nSubject: Boat", text: "TEXTWORDS")]])
        let smtp = FakeSubmissionServer()
        /// Each IMAP login as it came.
        let logins = Texts()
    }

    static let passwords = ["work": "hunter2-work", "home": "hunter2-home"]
    static let message = #"{"to":["bob@example.com"],"subject":"Boat","text":"TEXTWORDS"}"#

    let mail: ConfiguredMail
    let work: Servers
    let home: Servers
    let passwords: FakePasswords
    let clock: ManualClock
    let folder: String
    let token: AgentToken
    /// What the owner was told.
    let reports = Texts()
    /// What agents were told.
    let answers = Texts()
    let listener: InMemoryListener

    static func configuration(
        _ folder: String?, tokens: [(id: String, token: AgentToken)], roles: [String] = ["work", "home"], actions: String = #""headers", "read", "send""#,
        limit: Int? = 10, port: Int = 993
    ) throws -> MailConfiguration {
        func account(_ name: String) -> String {
            #""\#(name)": {"address": "\#(name)@example.com", "user": "user-\#(name)", "imap": {"server": "imap.\#(name).example.com", "port": \#(port)}, "#
                + #""smtp": {"server": "smtp.\#(name).example.com", "port": 465}\#(limit.map { ", \"recipientsPerDay\": \($0)" } ?? "")}"#
        }
        func role(_ name: String) -> String {
            let send = actions.contains("send") ? #", "send": {"recipients": ["bob@example.com"], "approval": "never", "replyOnly": false}"# : ""
            return #""\#(name)": {"account": "\#(name)", "actions": [\#(actions)], "folders": "any", "people": "anyone", "age": "any"\#(send)}"#
        }
        let tokens = tokens.map { #"{"id": "\#($0.id)", "sha256": "\#($0.token.hash)"}"# }.joined(separator: ", ")
        let text = """
            {"version": 1, \(folder.map { "\"dataFolder\": \"\($0)\"," } ?? "") "groups": {}, "listen": {"address": "127.0.0.1", "port": 0},
             "accounts": {\(account("work")), \(account("home"))}, "roles": {\(role("work")), \(role("home"))},
             "agents": {"helper": {"roles": [\(roles.map { "\"\($0)\"" }.joined(separator: ", "))], "tokens": [\(tokens)]}}}
            """
        let check = ConfigurationFile.check(Array(text.utf8), isServing: true)
        return try #require(check.configuration, "\(check.problems)")
    }

    /// - Parameters:
    ///   - source: makes another source of passwords for the data folder.
    ///   - prepare: gets the data folder before anything uses it.
    ///   - stopping: called while the server shuts down.
    static func run(
        limit: Int? = 10, actions: String = #""headers", "read", "send""#, passwords: FakePasswords? = nil,
        source: ((String) -> any PasswordSource)? = nil,
        prepare: (String) async throws -> Void = { try await ReadingServer.makeLedger(in: $0) },
        stopping: (World) async throws -> Void = { _ in }, _ body: (World) async throws -> Void
    ) async throws {
        let folder = try ReadingServer.makeFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try await prepare(folder)
        let world = try await World(folder, limit, actions, passwords ?? FakePasswords(Self.passwords.mapValues { .password($0) }), source?(folder))
        let server = Server(listeners: [world.listener], protocols: [HTTP1.withoutTimeouts], handler: MailServer.MiddlewareHandler(mail: world.mail.mail))
        let all = [world.work, world.home]
        try await withThrowingTaskGroup(of: Void.self) { group in
            for servers in all {
                group.addTask { await servers.imap.run() }
                group.addTask { await servers.smtp.run() }
            }
            defer {
                for servers in all {
                    servers.imap.stop()
                    servers.smtp.stop()
                }
            }
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { [mail = world.mail] in try await mail.run { try await server.run() } }
                defer { group.cancelAll() }
                _ = try await server.waitUntilRunning()
                while try await world.request("GET", "/mail/status").status == 503 { try await pause() }
                try await body(world)
                server.requestShutdown()
                try await stopping(world)
                try await group.waitForAll()
            }
        }
        try world.expectNoSecret()
    }

    private init(_ folder: String, _ limit: Int?, _ actions: String, _ passwords: FakePasswords, _ source: (any PasswordSource)?) async throws {
        let (work, home) = (Servers(), Servers())
        (self.folder, self.work, self.home, self.passwords) = (folder, work, home, passwords)
        (clock, token, listener) = (ManualClock(), AgentToken.random(), InMemoryListener())
        for servers in [work, home] { servers.imap.setFault { [logins = servers.logins] in Self.note($0, logins) } }
        mail = try await ConfiguredMail.connected(
            Self.configuration(folder, tokens: [("h1", token)], actions: actions, limit: limit), passwords: source ?? passwords, clock: clock,
            now: { testNow }, report: { [reports] in reports.add($0) }
        ) { server in
            FakeConnector {
                // Nothing else is ever connected.
                switch (server.name, server.port) {
                case ("imap.work.example.com", 993): try await work.imap.connect()
                case ("imap.home.example.com", 993): try await home.imap.connect()
                case ("smtp.work.example.com", 465): try await work.smtp.connect()
                case ("smtp.home.example.com", 465): try await home.smtp.connect()
                default: throw TransportError.failed(code: ENOENT)
                }
            }
        }
    }

    /// Remembers a login, and lets it pass.
    static func note(_ command: String, _ logins: Texts) -> FakeMailbox.Fault? {
        if command.hasPrefix("AUTHENTICATE") { logins.add(String(command.split(separator: " ").last ?? "")) }
        return nil
    }

    /// The form in which a password travels.
    static func login(_ account: String, _ password: String) -> String { Data("\0user-\(account)\0\(password)".utf8).base64EncodedString() }

    func configuration(_ tokens: [(id: String, token: AgentToken)]? = nil, roles: [String] = ["work", "home"], port: Int = 993) throws -> MailConfiguration {
        try Self.configuration(folder, tokens: tokens ?? [("h1", token)], roles: roles, port: port)
    }

    func request(_ method: String, _ path: String, key: String? = nil, body: String? = nil, as token: AgentToken? = nil) async throws -> Response {
        let client = await TestClient(listener)
        let headers = ["Authorization: Bearer \((token ?? self.token).reveal())", "Connection: close"]
            + (body == nil ? [] : [MailServer.json]) + (key.map { ["Idempotency-Key: \($0)"] } ?? [])
        try await client.send(method, path, headers: headers, body: body)
        var bytes = ByteBuffer()
        while try await client.transport.receive(into: &bytes, maxLength: 65_536) > 0 {}
        let response = try Response(bytes.withReadableSpan { span in span.indices.map { span[$0] } })
        answers.add(response.text)
        return response
    }

    func isAnswering() async -> Bool {
        let client = await TestClient(listener)
        let headers = ["Authorization: Bearer \(token.reveal())", "Connection: close"]
        guard (try? await client.send("GET", "/mail/status", headers: headers)) != nil else { return false }
        return (try? await client.read())?.contains(" 200 ") == true
    }

    /// Accepts a command, and returns its ID.
    func start(_ name: String, _ arguments: String = "{}", in account: String = "work", as token: AgentToken? = nil) async throws -> String {
        let accepted = try await request("POST", "/mail/accounts/\(account)/commands/\(name)", body: arguments, as: token)
        try #require(accepted.status == 202, "\(accepted.text)")
        return try #require(try accepted.json()["operation"] as? String)
    }

    /// The outcome of a command, as text.
    func outcome(_ id: String, in account: String = "work", as token: AgentToken? = nil) async throws -> String {
        while true {
            let outcome = try await request("GET", "/mail/accounts/\(account)/operations/\(id)", as: token)
            if outcome.status != 404 { return outcome.text }
        }
    }

    func command(_ name: String, _ arguments: String = "{}", in account: String = "work", as token: AgentToken? = nil) async throws -> String {
        try await outcome(try await start(name, arguments, in: account, as: token), in: account, as: token)
    }

    func waitForState(_ state: String, of id: String, in account: String = "work", as token: AgentToken? = nil) async throws {
        while try await !command("submission_status", #"{"submission":"\#(id)"}"#, in: account, as: token).contains(#""state":"\#(state)""#) {
            try await pause()
        }
    }

    func waitForReports(_ count: Int) async throws { while reports.all.count < count { try await pause() } }

    func auditText() throws -> String { String(decoding: try Data(contentsOf: URL(filePath: folder + "/audit.jsonl")), as: UTF8.self) }

    /// No password, token, text of mail or word of a server is anywhere but where it belongs.
    private func expectNoSecret() throws {
        var secrets = [serverWords, token.reveal(), "hunter2", "user-work", "user-home"]
        for (account, password) in Self.passwords { secrets.append(Self.login(account, password)) }
        let audit = (try? auditText()) ?? ""
        for secret in secrets {
            for text in answers.all + reports.all + [audit] { #expect(!text.contains(secret), "\(secret)") }
        }
        for text in reports.all + [audit] { #expect(!text.contains("TEXTWORDS")) }
    }
}

private let unavailable = "The mail server can't be used now."
private let search = #"{"folder":"INBOX"}"#

@Suite(.timeLimit(.minutes(1))) struct ConnectedAccountsTests {
    @Test func eachAccountUsesItsOwnServersAndPassword() async throws {
        try await World.run { (mail: World) async throws in
            // Nothing is asked for or connected before an agent needs it.
            #expect(mail.passwords.asked == [] && mail.work.imap.connections == 0 && mail.home.imap.connections == 0)
            #expect(mail.mail.isConnected && mail.mail.ledgerProblem == nil)
            #expect(try await mail.command("search_messages", search).contains("Boat"))
            #expect(mail.passwords.asked == ["work"] && mail.home.imap.connections == 0)

            for (account, servers, other) in [("work", mail.work, mail.home), ("home", mail.home, mail.work)] {
                let before = other.smtp.sent.count
                let id = try await mail.start("submit_message", World.message, in: account)
                #expect(try await mail.outcome(id, in: account).contains(#""submission":"\#(id)""#))
                try await mail.waitForState("sent", of: id, in: account)
                #expect(servers.smtp.sent.map(\.recipients) == [["bob@example.com"]])
                #expect(servers.smtp.sent.first?.text.contains("From: \(account)@example.com\n") == true)
                #expect(servers.smtp.logins == [World.login(account, try #require(World.passwords[account]))])
                #expect(other.smtp.sent.count == before)
            }
            #expect(try await mail.command("search_messages", search, in: "home").contains("Boat"))
            for (account, servers) in [("work", mail.work), ("home", mail.home)] {
                #expect(servers.logins.all == [World.login(account, try #require(World.passwords[account]))])
            }
            #expect(mail.reports.all == [])
            let audit = try mail.auditText()
            #expect(audit.contains(#""action":"search""#) && audit.contains(#""action":"send""#))
        }
    }

    /// The password is read again for each connection, so a new one needs no restart.
    @Test func aPasswordIsAskedForEachConnection() async throws {
        try await World.run { (mail: World) async throws in
            _ = try await mail.command("list_folders")
            _ = try await mail.command("list_folders")
            #expect(mail.passwords.asked == ["work"])
            mail.passwords.set(.password("hunter2-new"), for: "work")
            // The connection was unused for long enough.
            try await mail.clock.waitForSleeper(within: .seconds(300))
            mail.clock.advance(by: .seconds(300))
            while mail.work.imap.commands.last != "LOGOUT" { try await pause() }
            #expect(try await mail.command("list_folders").contains("INBOX"))
            #expect(mail.passwords.asked == ["work", "work"])
            #expect(mail.work.logins.all == [World.login("work", "hunter2-work"), World.login("work", "hunter2-new")])
        }
    }

    /// The real file, with an invented password. One account has none, then gets one, and then it is for another server.
    @Test func passwordsFromTheFile() async throws {
        try await World.run(source: { PasswordFile(dataFolder: $0) }) { (mail: World) async throws in
            let file = PasswordFile(dataFolder: mail.folder)
            let accounts = try mail.configuration().accounts
            let (work, home) = (try #require(accounts.first { $0.name.description == "work" }), try #require(accounts.first { $0.name.description == "home" }))
            try file.store("hunter2-home", for: home, owner: geteuid())
            #expect(try await mail.command("list_folders").contains(unavailable))
            #expect(mail.work.imap.connections == 0 && mail.reports.all.count == 1 && mail.reports.all[0].contains("there is no password for it"))
            #expect(try await mail.command("list_folders", in: "home").contains("INBOX"))
            #expect(mail.home.logins.all == [World.login("home", "hunter2-home")])

            // Without a restart.
            try file.store("hunter2-work", for: work, owner: geteuid())
            mail.clock.advance(by: .seconds(60))
            #expect(try await mail.command("list_folders").contains("INBOX"))
            #expect(mail.work.logins.all == [World.login("work", "hunter2-work")])

            // The connection for sending is a new one, and asks again.
            let other = MailConfiguration.Account(
                name: work.name, address: work.address, user: work.user, imap: work.imap, smtp: .init(name: "smtp.example.org", port: 465), limit: work.limit)
            try file.store("hunter2-other", for: other, owner: geteuid())
            _ = try await mail.start("submit_message", World.message)
            try await mail.waitForReports(3)
            #expect(mail.reports.all.last?.contains("its password was stored for another server or user name") == true)
            #expect(mail.work.smtp.logins == [])
        }
    }

    // MARK: Accounts that fail

    @Test func anAccountThatFailsDoesNotAffectTheOther() async throws {
        try await World.run { (mail: World) async throws in
            let place = #"account "work", IMAP server imap.work.example.com, port 993: "#
            mail.work.imap.setFault { $0.hasPrefix("AUTHENTICATE") ? .reply("NO hunter2-work") : nil }
            #expect(try await mail.command("list_folders").contains(unavailable))
            #expect(mail.reports.all == [place + "the server refused the login. It is tried again later. Other accounts aren't affected"])
            // It isn't tried again at once, and the other one works.
            #expect(try await mail.command("list_folders").contains(unavailable))
            #expect(mail.work.imap.connections == 1)
            #expect(try await mail.command("list_folders", in: "home").contains("INBOX"))

            // The same again isn't reported again.
            mail.clock.advance(by: .seconds(60))
            #expect(try await mail.command("list_folders").contains(unavailable))
            #expect(mail.work.imap.connections == 2 && mail.reports.all.count == 1)

            mail.work.imap.setFault { _ in nil }
            mail.clock.advance(by: .seconds(120))
            #expect(try await mail.command("list_folders").contains("INBOX"))
            #expect(mail.reports.all.count == 2 && mail.reports.all.last == place + "it works again")
        }
    }

    /// Nothing is done that can't be written down, and the owner hears why.
    @Test func anAuditLogThatOthersCanReadIsReported() async throws {
        try await World.run { (mail: World) async throws in
            _ = try await mail.command("list_folders")
            #expect(mail.reports.all == [])
            for (mode, count) in [(0o644, 1), (0o644, 1), (0o600, 2)] {
                try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: mail.folder + "/audit.jsonl")
                let answer = try await mail.command("list_folders")
                #expect(answer.contains("INBOX") == (mode == 0o600) && mail.reports.all.count == count)
            }
            #expect(mail.reports.all[0].hasPrefix("the audit log in ") && mail.reports.all[0].contains("audit.jsonl must be an ordinary file"))
            #expect(mail.reports.all[1].hasSuffix(": it works again"))
        }
    }

    @Test func aSubmissionServerThatFailsIsReportedOnce() async throws {
        try await World.run { (mail: World) async throws in
            let place = #"account "work", SMTP server smtp.work.example.com, port 465: "#
            mail.work.smtp.set(.fails)
            let id = try await mail.start("submit_message", World.message)
            try await mail.waitForReports(1)
            #expect(mail.reports.all == [place + "the connection broke. It is tried again later. Other accounts aren't affected"])
            let other = try await mail.start("submit_message", World.message, in: "home")
            try await mail.waitForState("sent", of: other, in: "home")
            #expect(try await mail.command("list_folders").contains("INBOX"))

            mail.work.smtp.set(.works)
            mail.work.smtp.set(.refusesLogin)
            while mail.reports.all.count < 2 {
                mail.clock.advance(by: .seconds(1))
                for _ in 0..<50 { await Task.yield() }
            }
            #expect(mail.reports.all.last?.hasPrefix(place + "the server refused the login") == true)
            try await mail.waitForState("not_sent", of: id)

            mail.work.smtp.set(nil)
            let next = try await mail.start("submit_message", World.message.replacing("Boat", with: "Next"))
            // Not at once after a refused login.
            while mail.reports.all.count < 3 {
                mail.clock.advance(by: .seconds(1))
                for _ in 0..<50 { await Task.yield() }
            }
            try await mail.waitForState("sent", of: next)
            #expect(mail.reports.all.last == place + "it works again")
        }
    }

    @Test(arguments: [
        (.problem(.missing), PasswordProblem.missing.description), (.problem(.storedForOther), PasswordProblem.storedForOther.description),
        (.problem(.notPrivate), PasswordProblem.notPrivate.description), (.problem(.damaged), PasswordProblem.damaged.description),
        (.problem(.unavailable), "its password can't be read now"), (.password(""), "its password is empty, too long or has a line break"),
        (.password("hunter2\r\nA1 LOGOUT"), "its password is empty, too long or has a line break"),
        (.password(String(repeating: "hunter2", count: 200)), "its password is empty, too long or has a line break"),
        (.hangs, "its password didn't come in time"),
    ] as [(FakePasswords.Answer, String)])
    fileprivate func withoutAPasswordNothingIsSentToTheServer(answer: FakePasswords.Answer, words: String) async throws {
        let passwords = FakePasswords(["work": answer, "home": .password("hunter2-home")])
        try await World.run(passwords: passwords) { (mail: World) async throws in
            let id = try await mail.start("list_folders")
            if case .hangs = answer {
                while mail.passwords.asked == [] { try await pause() }
                try await mail.clock.waitForSleeper(within: PasswordRequest.limit)
                mail.clock.advance(by: PasswordRequest.limit)
            }
            #expect(try await mail.outcome(id).contains(unavailable))
            #expect(mail.reports.all.count == 1 && mail.reports.all.first?.contains(": \(words). It is tried") == true, "\(mail.reports.all)")
            #expect(mail.work.logins.all == [] && mail.work.imap.commands == [] && mail.work.imap.connections == 0)
            let other = try await mail.command("list_folders", in: "home")
            #expect(other.contains("INBOX"), "\(other) \(mail.reports.all)")
        }
    }

    // MARK: Changed tokens and roles

    /// How the owner takes the access away. The last one is a file that needs a restart, of which only the revoking counts.
    enum Withdrawal: CaseIterable { case token, role, tokenBesidesARestart }

    @Test(arguments: Withdrawal.allCases) func aWaitingMessageStopsWithItsTokenOrRole(how: Withdrawal) async throws {
        try await World.run { (mail: World) async throws in
            mail.work.smtp.set(.fails)
            _ = try await mail.start("submit_message", World.message)
            try await mail.work.smtp.waitForAttempts(1)
            let new = AgentToken.random()
            switch how {
            case .token: #expect(try mail.mail.apply(mail.configuration([("h2", new)])).revoked == ["h1"])
            case .role: #expect(try mail.mail.apply(mail.configuration(roles: ["home"])).agents == ["helper"])
            case .tokenBesidesARestart:
                let refusal = try #require(throws: ConfiguredMail.Refusal.self) { try mail.mail.apply(mail.configuration([("h2", new)], port: 994)) }
                #expect(refusal.revoked == ["h1"] && refusal.unusedTokens == ["h2"])
            }
            #expect(try await mail.request("GET", "/mail/accounts/work/operations/\(String(repeating: "0", count: 64))").status == (how == .role ? 404 : 401))
            mail.work.smtp.set(.works)
            // The next try comes after 10 seconds, on the way to the server. Then the outbox drops the message.
            for _ in 0..<60 where try !mail.auditText().contains("tokenRevoked") && mail.work.smtp.sent.isEmpty {
                mail.clock.advance(by: .seconds(1))
                for _ in 0..<2000 { await Task.yield() }
            }
            #expect(try mail.auditText().contains(#""action":"send","#) && mail.auditText().contains("tokenRevoked"))
            #expect(mail.work.smtp.sent.isEmpty)
            if how == .token { #expect(try await mail.command("list_folders", as: new).contains("INBOX")) }
        }
    }

    /// A command waits behind one that is running. Its token goes, and its agent gets the account that it asks for.
    @Test func aRevokedTokenNeverGetsWhatANewRoleAllows() async throws {
        try await World.run(limit: nil, actions: #""headers""#) { (mail: World) async throws in
            mail.work.imap.setFault { $0.hasPrefix("LIST") ? .hold : nil }
            _ = try await mail.start("list_folders")
            try await mail.work.imap.waitForCommand("LIST")
            _ = try await mail.start("read_text", #"{"message":"7.5.INBOX"}"#)
            let new = AgentToken.random()
            let change = try World.configuration(mail.folder, tokens: [("h2", new)], actions: #""headers", "read""#, limit: nil)
            #expect(try mail.mail.apply(change).agents == ["helper"])
            mail.work.imap.release()
            #expect(try await mail.command("read_text", #"{"message":"7.5.INBOX"}"#, as: new).contains("TEXTWORDS"))
            // Only the new token's command read it.
            #expect(mail.work.imap.commands.filter { $0.contains("BODY.PEEK[]") }.count == 1)
        }
    }

    // MARK: The ledger

    enum BadLedger: CaseIterable { case noFolder, noFile, damaged, exposed, inUse }

    @Test(arguments: BadLedger.allCases) func withoutALedgerOnlyReadingWorks(bad: BadLedger) async throws {
        let other = Mutex<SendLedger?>(nil)
        let words = switch bad {
        case .noFolder, .noFile: "it is missing"
        case .damaged: "it is damaged"
        case .exposed: "others must have no access"
        case .inUse: "another PhotonMail has it"
        }
        try await World.run(prepare: { folder in
            if bad == .noFolder { return }
            try await ReadingServer.makeLedger(in: folder)
            let file = folder + "/ledger/ledger"
            switch bad {
            case .noFolder: break
            case .noFile: try FileManager.default.removeItem(atPath: file)
            case .damaged: try Data("not a ledger\n".utf8).write(to: URL(filePath: file))
            case .exposed: try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file)
            case .inUse:
                let ledger = SendLedger(folder: folder + "/ledger")
                _ = try await ledger.recall()
                other.withLock { $0 = ledger }
            }
        }) { (mail: World) async throws in
            #expect(mail.mail.ledgerProblem?.description.contains(words) == true, "\(String(describing: mail.mail.ledgerProblem))")
            #expect(try await mail.command("search_messages", search).contains("Boat"))
            for _ in 0..<2 { #expect(try await mail.command("submit_message", World.message).contains("PhotonMail didn't accept this message")) }
            #expect(mail.work.smtp.attempts == 0 && mail.passwords.asked == ["work"])
            // None was made, and the damaged one is as it was.
            let file = mail.folder + "/ledger/ledger"
            switch bad {
            case .noFolder: #expect(!FileManager.default.fileExists(atPath: mail.folder + "/ledger"))
            case .noFile: #expect(!FileManager.default.fileExists(atPath: file))
            case .damaged: #expect(try Data(contentsOf: URL(filePath: file)) == Data("not a ledger\n".utf8))
            case .exposed, .inUse: #expect(FileManager.default.fileExists(atPath: file))
            }
        }
    }

    @Test func theLimitOfTheAccountHolds() async throws {
        try await World.run(limit: 1) { (mail: World) async throws in
            let id = try await mail.start("submit_message", World.message)
            try await mail.waitForState("sent", of: id)
            #expect(try await mail.command("submit_message", World.message.replacing("Boat", with: "Next")).contains("didn't accept this message"))
            #expect(try mail.auditText().contains("sendLimitReached"))
            // Each account has its own.
            let other = try await mail.start("submit_message", World.message, in: "home")
            try await mail.waitForState("sent", of: other, in: "home")
            #expect(mail.work.smtp.sent.count == 1)
        }
    }

    /// Without a limit no role may send, and no ledger is needed.
    @Test func anAccountWithoutALimitCannotSend() async throws {
        try await World.run(limit: nil, actions: #""headers""#, prepare: { _ in }) { (mail: World) async throws in
            #expect(mail.mail.ledgerProblem == nil)
            #expect(try await mail.command("list_folders").contains("INBOX"))
            #expect(try await mail.command("submit_message", World.message).contains(#"doesn't allow \"send\""#))
            #expect(!FileManager.default.fileExists(atPath: mail.folder + "/ledger"))
        }
    }

    @Test func withoutAFolderForTheAuditLogNothingIsConnected() async throws {
        let configuration = try World.configuration(nil, tokens: [], actions: #""headers""#, limit: nil)
        await #expect(throws: ConfiguredMail.StartProblem.noDataFolder) {
            _ = try await ConfiguredMail.connected(
                configuration, passwords: FakePasswords([:]), clock: ManualClock(), now: { testNow }, report: { _ in }
            ) { _ in FakeMailbox([:]) }
        }
    }

    // MARK: Stopping

    /// What ends because PhotonMail stops isn't the server's fault.
    @Test func stoppingIsNotReportedAsAProblem() async throws {
        let kept = Mutex<World?>(nil)
        try await World.run(passwords: FakePasswords(["work": .hangs, "home": .hangs])) { (mail: World) async throws in
            kept.withLock { $0 = mail }
            _ = try await mail.start("list_folders")
            _ = try await mail.start("submit_message", World.message, in: "home")
            while mail.passwords.asked.count < 2 { try await pause() }
        }
        #expect(kept.withLock { $0?.reports.all } == [])
    }

    @Test func aMessageOnItsWayIsFinished() async throws {
        let done = Texts()
        try await World.run(stopping: { (mail: World) async throws in
            // The server has the whole message, and PhotonMail has stopped answering.
            try await mail.work.smtp.waitUntilHolding()
            while await mail.isAnswering() { try await pause() }
            #expect(try !mail.auditText().contains(#""result":"done""#))
            mail.work.smtp.release()
            while try !mail.auditText().contains(#""result":"done""#) { try await pause() }
            done.add("done")
        }) { (mail: World) async throws in
            mail.work.smtp.set(.holdsAnswer)
            _ = try await mail.start("submit_message", World.message)
            try await mail.work.smtp.waitUntilHolding()
        }
        #expect(done.all == ["done"])
    }
}
