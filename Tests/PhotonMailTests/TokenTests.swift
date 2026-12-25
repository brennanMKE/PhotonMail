import AgentInterface
import HTTP1
import HTTPCore
import HTTPServer
import HTTPTestSupport
import MailTestSupport
import Testing
@testable import PhotonMail

/// Tokens at the HTTP interface. The token itself is tested in AgentInterfaceTests.
@Suite(.timeLimit(.minutes(1))) struct TokenTests {
    static let paths = [
        ("GET", "/mail"), ("GET", "/mail/status"), ("POST", "/mail/status"), ("POST", MailServer.search), ("GET", "/mail/accounts/work/events"),
        ("GET", "/mail/accounts"), ("GET", "/mail/accounts/unknown/events"), ("POST", "/mail/mcp"), ("GET", "/mail/mcp"),
        ("GET", "/mail/accounts/work/operations/\(String(repeating: "0", count: 64))/content"),
        ("GET", "/mail/accounts/work/operations/\(String(repeating: "0", count: 64))"), ("DELETE", "/mail/unknown"), ("GET", "/mail/%00"),
    ]

    static func withoutDate(_ response: String) -> String {
        response.split(separator: "\r\n", omittingEmptySubsequences: false).filter { !$0.lowercased().hasPrefix("date:") }
            .joined(separator: "\r\n")
    }

    static func expectRefusal(_ response: String, sourceLocation: SourceLocation = #_sourceLocation) {
        let parts = withoutDate(response).components(separatedBy: "\r\n\r\n")
        #expect(parts.count == 2 && parts[1] == #"{"error":"unauthorized"}"#, sourceLocation: sourceLocation)
        #expect(Set(parts[0].lowercased().components(separatedBy: "\r\n")) == [
            "http/1.1 401 unauthorized", "www-authenticate: bearer", "cache-control: no-store", "x-content-type-options: nosniff",
            "content-type: application/json", "content-length: 24", "connection: close",
        ], sourceLocation: sourceLocation)
    }

    @Test func withoutAValidTokenEveryPathGivesTheSame401() async throws {
        try await MailServer.run { mail in
            let valid = mail.authorization
            let token = String(valid.dropFirst("Authorization: Bearer ".count))
            let revoked = try mail.issueToken(to: "tester", id: "old")
            #expect(mail.service.revoke("old"))
            let credentials: [[String]] = [
                [], ["Authorization:"], ["Authorization: Bearer"], ["Authorization: \(token)"], ["Authorization: Basic \(token)"],
                ["Authorization: Bearer \(AgentToken.random().reveal())"], [revoked],
                [String(valid.dropLast())], [valid + "0"], [valid + ", Bearer x"], [valid.uppercased()],
                [valid, valid], [valid, revoked], ["Authorization: x", valid], ["Proxy-" + valid], ["Cookie: token=\(token)"],
            ]
            var responses: Set<String> = []
            for headers in credentials {
                for (method, path) in Self.paths {
                    let response = try await mail.requestWithoutToken(method, path, headers: headers, body: method == "POST" ? "x" : nil)
                    Self.expectRefusal(response)
                    responses.insert(Self.withoutDate(response))
                }
            }
            #expect(responses.count == 1)
            // Nor does the state of the mail system show.
            mail.handOff.shutDown()
            let closed = try await mail.requestWithoutToken("GET", "/mail/status")
            #expect(responses == [Self.withoutDate(closed)])
        }
    }

    @Test func aTokenInTheURLNeverWorks() async throws {
        try await MailServer.run { mail in
            let token = mail.authorization.dropFirst("Authorization: Bearer ".count)
            for path in ["?token=\(token)", "?access_token=\(token)", "?Authorization=Bearer%20\(token)", "/\(token)"] {
                Self.expectRefusal(try await mail.requestWithoutToken("GET", "/mail/status" + path))
            }
        }
    }

    /// 403 comes first, and is the same with a token and without.
    @Test func strangersCannotTryTokens() async throws {
        try await MailServer.run { mail in
            var responses: Set<String> = []
            for headers in [[], [mail.authorization], ["Authorization: Bearer x"]] {
                let client = await mail.connect(from: .from("192.0.2.1"))
                try await client.send("GET", "/mail/status", headers: headers + ["Connection: close"])
                responses.insert(Self.withoutDate(try await client.read()))
            }
            #expect(responses.count == 1)
            #expect(responses.first?.hasPrefix("HTTP/1.1 403 ") == true)
        }
    }

    @Test func refusalDoesNotReadTheBody() async throws {
        try await MailServer.run { mail in
            let client = await mail.connect()
            try await client.send("POST", MailServer.search, headers: ["Content-Length: 1000000"])
            let response = try await client.read { $0.contains("\r\n\r\n") }
            #expect(response.hasPrefix("HTTP/1.1 401 "))
            await client.transport.close(.abort)
        }
    }

    @Test func withoutTokensNothingIsAccepted() async throws {
        let mail = try PhotonMail()
        let storage = HTTPRequestStorage()
        func append(_ text: String) -> ByteView {
            let start = storage.buffer.writerIndex
            storage.buffer.append(contentsOf: Array(text.utf8))
            return ByteView(offset: start, length: text.utf8.count)
        }
        let path = append("/mail/status")
        storage.fields.append(.host, nameView: append("host"), valueView: append("localhost"))
        storage.fields.append(
            .authorization, nameView: append("authorization"), valueView: append("Bearer \(AgentToken.random().reveal())"))
        let request = HTTPRequest(method: .get, path: path, headers: storage.fieldsView)
        let response = try await mail.handle(request, context: RequestContext(connection: .loopback), next: Elsewhere())
        #expect(response.status.code == 401)
    }

    /// The accounts are looked up after the token was accepted. Roles and tokens may change in between.
    @Test func aTokenRevokedDuringARequestGetsNoNewAccounts() async throws {
        let tokens = TokenRegistry()
        let token = AgentToken.random()
        try tokens.add(StoredToken(agent: alice, hash: token.hash))
        let handOff = MailHandOff(
            workers: [work: StallingWorker()], secret: .random(), clock: ManualClock(), isTokenValid: { tokens.isValid($0) })
        let service = MailService(handOff: handOff, tokens: tokens, clock: ManualClock()) { _ in
            _ = tokens.revoke("a1")
            return [work]
        }
        let mail = try PhotonMail(service: service)
        let listener = InMemoryListener()
        let server = Server(listeners: [listener], protocols: [HTTP1.withoutTimeouts], handler: MailServer.MiddlewareHandler(mail: mail))
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await server.run() }
            defer { group.cancelAll() }
            _ = try await server.waitUntilRunning()
            let client = await TestClient(listener)
            try await client.send("GET", "/mail/accounts", headers: ["Authorization: Bearer \(token.reveal())", "Connection: close"])
            #expect(try await client.read().hasSuffix(#"{"accounts":[]}"#))
            server.requestShutdown()
            try await group.waitForAll()
        }
    }

    @Test func eachTokenIsItsOwnAgent() async throws {
        try await MailServer.run { mail in
            let other = try mail.issueToken(to: "other", id: "o1")
            let events = try await mail.openEvents()
            let id = try await mail.submit("private")
            _ = try await events.read { $0.contains("event: finished\n") }
            #expect(try await mail.request("GET", "/mail/accounts/work/operations/\(id)").hasPrefix("HTTP/1.1 200 "))
            #expect(try await mail.request("GET", "/mail/accounts/work/operations/\(id)", as: other).hasPrefix("HTTP/1.1 404 "))
        }
    }

    /// One token by its ID, and all that aren't in a list.
    @Test(arguments: [false, true]) func revokingEndsStreamsAndRefusesWaitingCommands(byList: Bool) async throws {
        try await MailServer.run { mail in
            let otherToken = AgentToken.random()
            let other = "Authorization: Bearer \(otherToken.reveal())"
            let otherStored = StoredToken(agent: Agent(id: AgentID("other"), tokenID: "o1"), hash: otherToken.hash)
            try mail.tokens.add(otherStored)
            let theirs = try await mail.openEvents(as: other)
            let busy = try await mail.submit("stall", as: other)
            let events = try await mail.openEvents()
            // Keeps the agent waiting for its read after the old token is gone.
            let next = AgentToken.random()
            let new = "Authorization: Bearer \(next.reveal())"
            let stored = StoredToken(agent: Agent(id: AgentID("tester"), tokenID: "t2"), hash: next.hash)
            try mail.tokens.add(stored)
            let newEvents = try await mail.openEvents(as: new)
            let waiting = try await mail.submit("waiting")

            if byList {
                #expect(mail.service.revokeTokens(except: [otherStored, stored]) == ["t1"])
            } else {
                #expect(mail.service.revoke("t1"))
            }
            // The proper end of the response, after the reason.
            let ending = try await events.read { $0.hasSuffix("0\r\n\r\n") }
            #expect(ending.contains("event: refused\ndata: {\"reason\":\"token_refused\"}\n\n"))
            Self.expectRefusal(try await mail.request("GET", "/mail/status"))

            mail.worker.release()
            _ = try await theirs.read { $0.contains("\(busy)\",\"outcome\":\"done\"") }
            _ = try await newEvents.read { $0.contains("\(waiting)\",\"outcome\":\"not_done\",\"reason\":\"token_refused\"") }
            // The replacement carries on as the same agent.
            #expect(try await mail.request("GET", "/mail/accounts/work/operations/\(waiting)", as: new).contains("token_refused"))
            let id = try await mail.submit("again", as: new)
            _ = try await newEvents.read { $0.contains("\(id)\",\"outcome\":\"done\"") }
            #expect(!mail.service.revoke("t1"))
        }
    }
}
