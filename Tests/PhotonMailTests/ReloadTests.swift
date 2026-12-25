import MailTestSupport
import AgentInterface
import Foundation
import HTTP1
import HTTPCore
import HTTPServer
import HTTPTestSupport
import Policy
import Testing
@testable import PhotonMail

/// A configuration that tests change. Nothing here opens a socket, and 192.0.2.1 is for documentation only.
private struct Draft {
    var address = "192.0.2.1"
    var port = 8443
    var names = ["mail.example.com", "box.example.com"]
    var certificate = "cert.pem"
    var privateKey = "key.pem"
    var workUser = "me"
    var workLimit = 50
    var dataFolder = "/var/lib/photonmail"
    var accounts = ["work", "private"]
    /// Agents with their roles, `ID: (hash, is revoked)` of their tokens.
    var agents: [(name: String, roles: [String], tokens: [(id: String, hash: TokenHash, isRevoked: Bool)])] = []
    var actions = #""headers""#

    var text: String {
        func list(_ texts: [String]) -> String { texts.joined(separator: ", ") }
        let accounts = accounts.map { name in
            let user = name == "work" ? workUser : "me"
            return #""\#(name)": {"address": "me@example.com", "user": "\#(user)", "imap": {"server": "imap.example.com", "port": 993}, "#
                + #""smtp": {"server": "smtp.example.com", "port": 465}\#(name == "work" ? ", \"recipientsPerDay\": \(workLimit)" : "")}"#
        }
        let roles = self.accounts.map {
            #""\#($0)": {"account": "\#($0)", "actions": [\#(actions)], "folders": "any", "people": "anyone", "age": "any"}"#
        }
        let agents = agents.map { agent in
            let tokens = agent.tokens.map { #"{"id": "\#($0.id)", "sha256": "\#($0.hash)", "revoked": \#($0.isRevoked)}"# }
            return #""\#(agent.name)": {"roles": [\#(list(agent.roles.map { "\"\($0)\"" }))], "tokens": [\#(list(tokens))]}"#
        }
        return """
            {"version": 1, "dataFolder": "\(dataFolder)", "groups": {}, "listen": {"address": "\(address)", "port": \(port),
             "names": [\(list(names.map { "\"\($0)\"" }))], "certificate": "\(certificate)", "privateKey": "\(privateKey)"},
             "accounts": {\(list(accounts))}, "roles": {\(list(roles))}, "agents": {\(list(agents))}}
            """
    }

    func check(isServing: Bool = true) -> ConfigurationCheck { ConfigurationFile.check(Array(text.utf8), isServing: isServing) }
    func configuration() throws -> MailConfiguration {
        let result = check()
        return try #require(result.configuration, "\(result.problems)")
    }
}

/// A running PhotonMail with two agents, and what they send.
private struct Running {
    let one = AgentToken.random()
    let two = AgentToken.random()
    let other = AgentToken.random()
    var draft = Draft()
    let mail: ConfiguredMail
    let listener = InMemoryListener()

    private init() throws {
        draft.agents = [
            ("helper", ["work"], [("h1", one.hash, false), ("h2", two.hash, false)]), ("other", ["work"], [("o1", other.hash, false)]),
        ]
        mail = try ConfiguredMail(draft.configuration())
    }

    static func run(_ body: (Running) async throws -> Void) async throws {
        let running = try Running()
        let server = Server(
            listeners: [running.listener], protocols: [HTTP1()], handler: MailServer.MiddlewareHandler(mail: running.mail.mail))
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await server.run() }
            defer { group.cancelAll() }
            _ = try await server.waitUntilRunning()
            // The mail system starts a moment after the server.
            while try await running.request("GET /mail/status", running.other).hasPrefix("HTTP/1.1 503 ") { try await pause() }
            try await body(running)
            server.requestShutdown()
            try await group.waitForAll()
        }
    }

    func apply(_ change: (inout Draft) -> Void) throws -> ConfiguredMail.Change {
        var draft = draft
        change(&draft)
        return try mail.apply(draft.configuration())
    }

    /// Why the change can't be used as a whole, and what it did all the same.
    func refusal(_ change: (inout Draft) -> Void, sourceLocation: SourceLocation = #_sourceLocation) throws -> ConfiguredMail.Refusal {
        try #require(throws: ConfiguredMail.Refusal.self, sourceLocation: sourceLocation) { try apply(change) }
    }

    func expectRefused(_ tokens: AgentToken..., sourceLocation: SourceLocation = #_sourceLocation) async throws {
        for token in tokens { TokenTests.expectRefusal(try await request("GET /mail/accounts", token), sourceLocation: sourceLocation) }
    }

    func send(_ request: String, _ token: AgentToken, _ headers: [String] = [], body: String? = nil) async throws -> TestClient {
        let parts = request.split(separator: " ")
        let client = await TestClient(listener)
        try await client.send(String(parts[0]), String(parts[1]), headers: ["Authorization: Bearer \(token.reveal())"] + headers, body: body)
        return client
    }

    func request(_ request: String, _ token: AgentToken) async throws -> String {
        try await send(request, token, ["Connection: close"]).read()
    }

    /// The body of the answer.
    func accounts(_ token: AgentToken) async throws -> String {
        try #require(try await request("GET /mail/accounts", token).components(separatedBy: "\r\n\r\n").last)
    }

    func openEvents(_ token: AgentToken) async throws -> TestClient {
        let client = try await send("GET /mail/accounts/work/events", token)
        _ = try await client.read { $0.contains("event: opened\ndata: {}\n\n") }
        return client
    }
}

private let onlyWork = #"{"accounts":[{"name":"work"}]}"#
private let onlyPrivate = #"{"accounts":[{"name":"private"}]}"#
private let json = "Content-Type: application/json"

@Suite(.timeLimit(.minutes(1))) struct ReloadTests {
    @Test(arguments: [true, false]) func aRevokedOrMissingTokenStops(isListed: Bool) async throws {
        try await Running.run { mail in
            let (events, kept, others) = (try await mail.openEvents(mail.one), try await mail.openEvents(mail.two), try await mail.openEvents(mail.other))
            let change = try mail.apply { draft in
                if isListed { draft.agents[0].tokens[0].isRevoked = true } else { draft.agents[0].tokens.removeFirst() }
            }
            #expect(change == .init(added: [], revoked: ["h1"], agents: [], isClosed: false))
            #expect("\(change)" == #"revoked token: "h1""#)
            #expect(try await events.read { $0.hasSuffix("0\r\n\r\n") }.contains(#"{"reason":"token_refused"}"#))
            #expect(try await mail.request("GET /mail/status", mail.one).hasPrefix("HTTP/1.1 401 "))
            // The others don't notice.
            for (client, token) in [(kept, mail.two), (others, mail.other)] {
                #expect(try await mail.accounts(token) == onlyWork)
                let sent = try await mail.send("POST /mail/accounts/work/commands/list_folders", token, [json, "Connection: close"], body: "{}").read()
                #expect(sent.hasPrefix("HTTP/1.1 202 "))
                #expect(try await client.read { $0.contains("event: finished") }.contains("isn't connected"))
            }

            // It can't come back, neither like that nor under another name, and nothing else of such a file counts.
            let new = AgentToken.random()
            for (refusal, tokens) in [
                (.revoked("h1"), [("h1", mail.one.hash, false)]), (.sameToken("h3"), [("h3", mail.one.hash, false)]),
                (.idInUse("h1"), [("h1", AgentToken.random().hash, false)]),
            ] as [(TokenRegistry.Problem, [(id: String, hash: TokenHash, isRevoked: Bool)])] {
                let result = try mail.refusal { draft in
                    draft.agents[0].tokens = tokens + [("h2", mail.two.hash, false), ("new", new.hash, false)]
                    draft.agents[1].roles = ["private"]
                }
                #expect(result == .init(
                    reason: .token(refusal), revoked: [], unusedTokens: [tokens[0].id, "new"], unchangedAgents: ["other"], isClosed: false))
                for token in [mail.one, new] { #expect(try await mail.request("GET /mail/status", token).hasPrefix("HTTP/1.1 401 ")) }
                for token in [mail.two, mail.other] { #expect(try await mail.accounts(token) == onlyWork) }
            }
        }
    }

    @Test func newTokensAgentsAndRoles() async throws {
        try await Running.run { mail in
            let (new, third) = (AgentToken.random(), AgentToken.random())
            let change = try mail.apply { draft in
                draft.agents[0].tokens.append(("h3", new.hash, false))
                draft.agents[1].roles = ["work", "private"]
                draft.agents.append(("third", ["private"], [("t1", third.hash, false)]))
            }
            #expect(change == .init(added: ["h3", "t1"], revoked: [], agents: ["other", "third"], isClosed: false))
            #expect("\(change)" == #"new tokens: "h3", "t1"; other roles for "other", "third""#)
            for token in [mail.one, mail.two, new] { #expect(try await mail.accounts(token) == onlyWork) }
            #expect(try await mail.accounts(third) == onlyPrivate)
            #expect(try await mail.accounts(mail.other) == #"{"accounts":[{"name":"work"},{"name":"private"}]}"#)

            // An agent that is gone.
            let removal = try mail.apply { $0.agents.remove(at: 0) }
            #expect(removal.revoked == ["h1", "h2", "h3", "t1"] && removal.agents == ["helper", "other", "third"])
            for token in [mail.one, mail.two, new, third] { #expect(try await mail.request("GET /mail/status", token).hasPrefix("HTTP/1.1 401 ")) }
            #expect(try await mail.accounts(mail.other) == onlyWork)
        }
    }

    /// Streams of an account end with the role for it, and the token works on.
    @Test func aRoleThatIsTakenAwayEndsStreams() async throws {
        try await Running.run { mail in
            let (events, others) = (try await mail.openEvents(mail.one), try await mail.openEvents(mail.other))
            // Another role for the same account ends nothing. The next change tells whether it did.
            #expect(try mail.apply { $0.actions = #""headers", "read""# }.agents == ["helper", "other"])
            #expect(try mail.apply { $0.agents[0].roles = ["private"] }.revoked == [])
            let ending = try await events.read { $0.hasSuffix("0\r\n\r\n") }
            #expect(ending.contains(#"event: refused\#ndata: {"reason":"account_refused"}"#))
            #expect(try await mail.accounts(mail.one) == onlyPrivate)
            for path in ["GET /mail/accounts/work/events", "GET /mail/accounts/work/operations/\(String(repeating: "0", count: 64))"] {
                #expect(try await mail.request(path, mail.one).hasPrefix("HTTP/1.1 404 "))
            }
            _ = try await mail.send("POST /mail/accounts/work/commands/list_folders", mail.other, [json], body: "{}").read { $0.contains("202") }
            _ = try await others.read { $0.contains("event: finished") }
        }
    }

    /// The head of a request is there, and its body comes after the change.
    @Test(arguments: ["/mail/accounts/work/commands/list_folders", "/mail/mcp"]) func aChangeInTheMiddleOfARequest(path: String) async throws {
        try await Running.run { mail in
            let call = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_accounts","arguments":{}}}"#
            let body = path == "/mail/mcp" ? call : "{}"
            var clients: [TestClient] = []
            for token in [mail.one, mail.two, mail.other] {
                let client = try await mail.send(
                    "POST \(path)", token,
                    [json, "MCP-Protocol-Version: 2025-11-25", "Connection: close", "Expect: 100-continue", "Content-Length: \(body.utf8.count)"])
                // The server asks for the body only when PhotonMail reads it, so the token was accepted.
                _ = try await client.read { $0.contains("100 Continue\r\n\r\n") }
                clients.append(client)
            }
            // The first token goes, and its agent gets another account with the second.
            _ = try mail.apply { draft in
                draft.agents[0].tokens.removeFirst()
                draft.agents[0].roles = ["private"]
            }
            var responses: [String] = []
            for client in clients {
                try await client.transport.send(ByteBuffer(bytes: body.utf8), endOfStream: false)
                responses.append(try await client.read())
            }
            TokenTests.expectRefusal(responses[0])
            if path == "/mail/mcp" {
                #expect(responses[1].contains("private") && !responses[1].contains("work"))
                #expect(responses[2].contains("work") && !responses[2].contains("private"))
            } else {
                #expect(responses[1].hasPrefix("HTTP/1.1 404 ") && responses[2].hasPrefix("HTTP/1.1 202 "))
            }
        }
    }

    /// The owner took the last token out, so it must not work on. At the start this is a mistake.
    @Test(arguments: [true, false]) func withoutAnyTokenNobodyGetsIn(isListed: Bool) async throws {
        try await Running.run { mail in
            let events = try await mail.openEvents(mail.other)
            func close(_ draft: inout Draft) {
                for agent in draft.agents.indices {
                    if !isListed { draft.agents[agent].tokens = [] }
                    for token in draft.agents[agent].tokens.indices { draft.agents[agent].tokens[token].isRevoked = true }
                }
            }
            var draft = mail.draft
            close(&draft)
            #expect(draft.check(isServing: false).problems.contains { $0.message.contains("needs a token that isn't revoked") })
            let change = try mail.apply(close)
            #expect(change.isClosed && change.revoked == ["h1", "h2", "o1"])
            #expect("\(change)".hasSuffix("; no token works now, so nobody can connect"))
            _ = try await events.read { $0.hasSuffix("0\r\n\r\n") }
            for token in [mail.one, mail.two, mail.other] {
                TokenTests.expectRefusal(try await mail.request("GET /mail/accounts", token))
            }
            // And a new one opens it again.
            let new = AgentToken.random()
            #expect(try !mail.apply { $0.agents = [("helper", ["work"], [("h9", new.hash, false)])] }.isClosed)
            #expect(try await mail.accounts(new) == onlyWork)
        }
    }

    @Test func whatNeedsARestartIsNamedAndNothingElseIsApplied() async throws {
        try await Running.run { mail in
            for (keys, change) in [
                (["listen.address"], { $0.address = "127.0.0.1" }), (["listen.address"], { $0.address = "0.0.0.0" }),
                (["listen.port"], { $0.port = 8444 }), (["dataFolder"], { $0.dataFolder = "/var/lib/other" }),
                ([#"accounts ("work")"#], { $0.workLimit = 51 }), (["listen.names"], { $0.names = ["mail.example.com"] }),
                (["listen.certificate"], { $0.certificate = "other.pem" }), (["listen.privateKey"], { $0.privateKey = "other.pem" }),
                ([#"accounts ("work")"#], { $0.workUser = "you" }), ([#"accounts ("private")"#], { $0.accounts = ["work"] }),
                ([#"accounts ("third")"#], { $0.accounts.append("third") }),
                (["listen.port", "listen.names", #"accounts ("work")"#], { ($0.port, $0.names, $0.workUser) = (1, ["x.example.com"], "you") }),
            ] as [([String], (inout Draft) -> Void)] {
                let new = AgentToken.random()
                let refusal = try mail.refusal { draft in
                    change(&draft)
                    draft.agents[0].tokens.append(("h3", new.hash, false))
                    draft.agents[1].roles = []
                }
                #expect(refusal == .init(
                    reason: .needsRestart(keys), revoked: [], unusedTokens: ["h3"], unchangedAgents: ["other"], isClosed: false))
                try await mail.expectRefused(new)
                for token in [mail.one, mail.two, mail.other] { #expect(try await mail.accounts(token) == onlyWork, "\(keys)") }
            }
            #expect("\(ConfiguredMail.Reason.needsRestart(["a", "b"]))" == "these changes need a restart: a, b")
            // The order means nothing.
            let change = try mail.apply { draft in
                draft.accounts.reverse()
                draft.names.reverse()
                draft.agents.reverse()
            }
            #expect(change == .init(added: [], revoked: [], agents: [], isClosed: false) && "\(change)" == "no token or role is different")
        }
    }

    /// What only takes access away doesn't wait for a restart. What gives it does.
    @Test(arguments: [true, false]) func revokedTokensStopAlsoIfARestartIsNeeded(isListed: Bool) async throws {
        try await Running.run { mail in
            let (events, kept, others) = (try await mail.openEvents(mail.one), try await mail.openEvents(mail.two), try await mail.openEvents(mail.other))
            let (new, third) = (AgentToken.random(), AgentToken.random())
            func change(_ draft: inout Draft) {
                if isListed { draft.agents[0].tokens[0].isRevoked = true } else { draft.agents[0].tokens.removeFirst() }
                draft.agents[0].tokens.append(("h3", new.hash, false))
                draft.agents[0].roles = ["work", "private"]
                draft.agents.append(("third", ["private"], [("t1", third.hash, false)]))
            }
            let refusal = try mail.refusal { draft in
                change(&draft)
                draft.port = 1
            }
            #expect(refusal == .init(
                reason: .needsRestart(["listen.port"]), revoked: ["h1"], unusedTokens: ["h3", "t1"], unchangedAgents: ["helper", "third"],
                isClosed: false))
            #expect("\(refusal)" == #"revoked token: "h1". Nothing else was applied, also not the tokens "h3", "t1" and other roles for "helper", "third": "#
                + "these changes need a restart: listen.port")
            #expect(try await events.read { $0.hasSuffix("0\r\n\r\n") }.contains(#"{"reason":"token_refused"}"#))
            try await mail.expectRefused(mail.one, new, third)
            for (client, token) in [(kept, mail.two), (others, mail.other)] {
                #expect(try await mail.accounts(token) == onlyWork)
                _ = try await mail.send("POST /mail/accounts/work/commands/list_folders", token, [json, "Connection: close"], body: "{}").read()
                _ = try await client.read { $0.contains("event: finished") }
            }

            // The same without what needs a restart: all of it counts now.
            #expect(try mail.apply(change) == .init(added: ["h3", "t1"], revoked: [], agents: ["helper", "third"], isClosed: false))
            for token in [mail.two, new] { #expect(try await mail.accounts(token) == #"{"accounts":[{"name":"work"},{"name":"private"}]}"#) }
            #expect(try await mail.accounts(third) == onlyPrivate)
            try await mail.expectRefused(mail.one)
        }
    }

    @Test func revokedTokensStopAlsoIfTheTokensCannotBeUsed() async throws {
        try await Running.run { mail in
            _ = try mail.apply { $0.agents[0].tokens.removeFirst() }
            let events = try await mail.openEvents(mail.two)
            // The first token comes back, and the second one goes.
            let new = AgentToken.random()
            let refusal = try mail.refusal { draft in
                draft.agents[0].tokens = [("h1", mail.one.hash, false), ("h3", new.hash, false)]
                draft.agents[1].roles = ["private"]
            }
            #expect(refusal == .init(
                reason: .token(.revoked("h1")), revoked: ["h2"], unusedTokens: ["h1", "h3"], unchangedAgents: ["other"], isClosed: false))
            _ = try await events.read { $0.hasSuffix("0\r\n\r\n") }
            try await mail.expectRefused(mail.one, mail.two, new)
            #expect(try await mail.accounts(mail.other) == onlyWork)

            // The last one that works.
            let last = try mail.refusal { draft in
                draft.agents[0].tokens = [("h1", mail.one.hash, false)]
                draft.agents[1].tokens = []
            }
            #expect(last.isClosed && last.revoked == ["o1"])
            #expect("\(last)".hasPrefix(
                #"revoked token: "o1"; no token works now, so nobody can connect. Nothing else was applied, also not the token "h1": the token "h1" was revoked"#))
            try await mail.expectRefused(mail.one, mail.two, mail.other)

            let change = try mail.apply { $0.agents = [("helper", ["private"], [("h3", new.hash, false)])] }
            #expect(change == .init(added: ["h3"], revoked: [], agents: ["helper", "other"], isClosed: false))
            #expect(try await mail.accounts(new) == onlyPrivate)
        }
    }

    /// Everything but the last token is needed from a running program too.
    @Test func otherwiseTheRulesAreThoseOfTheStart() {
        var draft = Draft()
        draft.agents = [("helper", ["work"], [])]
        #expect(draft.check().configuration != nil && draft.check(isServing: false).configuration == nil)
        for (old, new) in [
            (#""names": ["mail.example.com", "box.example.com"], "#, ""), (#", "certificate": "cert.pem", "privateKey": "key.pem""#, ""),
            (#", "privateKey": "key.pem""#, ""), (#""version": 1"#, #""version": 1, "password": "x""#),
        ] {
            #expect(draft.text.contains(old))
            let text = draft.text.replacingOccurrences(of: old, with: new)
            #expect(ConfigurationFile.check(Array(text.utf8), isServing: true).configuration == nil, "\(new)")
        }
    }
}
