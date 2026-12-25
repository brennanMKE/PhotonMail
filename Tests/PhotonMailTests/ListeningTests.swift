import MailTestSupport
import AgentInterface
import Foundation
import HTTP1
import HTTPCore
import HTTPServer
import HTTPTestSupport
import Testing
@testable import PhotonMail

private let hashA = String(repeating: "a", count: 64)
private let hashB = String(repeating: "b", count: 64)

/// Right for other machines. Nothing here opens a socket, and 192.0.2.1 is for documentation only.
private let remote = """
    {"version": 1, "groups": {},
     "listen": {"address": "192.0.2.1", "port": 8443, "names": ["Mail.example.com", "box.example.com"],
       "certificate": "cert.pem", "privateKey": "/tls/key.pem"},
     "accounts": {"work": {"address": "me@example.com", "user": "me",
       "imap": {"server": "imap.example.com", "port": 993}, "smtp": {"server": "smtp.example.com", "port": 465}},
       "private": {"address": "me@example.org", "user": "me",
       "imap": {"server": "imap.example.org", "port": 993}, "smtp": {"server": "smtp.example.org", "port": 465}}},
     "roles": {"reader": {"account": "work", "actions": ["headers"], "folders": "any", "people": "anyone", "age": "any"},
       "other": {"account": "private", "actions": ["headers"], "folders": "any", "people": "anyone", "age": "any"}},
     "agents": {"helper": {"roles": ["reader"], "tokens": [
         {"id": "h2", "sha256": "\(hashA)"}, {"id": "h1", "sha256": "\(hashB)", "revoked": true}]},
       "second": {"roles": ["other"]}}}
    """

private func check(_ changes: [(old: String, new: String)] = []) -> ConfigurationCheck {
    var text = remote
    for (old, new) in changes {
        precondition(text.components(separatedBy: old).count == 2, "\(old) must be there once")
        text = text.replacingOccurrences(of: old, with: new)
    }
    return checkConfiguration(Array(text.utf8))
}

private let noFiles = (old: ",\n   " + #""certificate": "cert.pem", "privateKey": "/tls/key.pem""#, new: "")
private let noNames = (old: #", "names": ["Mail.example.com", "box.example.com"]"#, new: "")

@Suite(.timeLimit(.minutes(1))) struct ListeningTests {
    @Test func everyPartIsRead() throws {
        let result = check()
        #expect(result.problems == [])
        let configuration = try #require(result.configuration)
        #expect(configuration.listening == .init(
            address: "192.0.2.1", port: 8443, isLoopback: false, names: ["mail.example.com", "box.example.com"],
            tls: .init(certificate: "cert.pem", privateKey: "/tls/key.pem")))
        let helper = try #require(configuration.agents.first)
        let hash = try #require(TokenHash(hashA))
        #expect(helper.tokens == [StoredToken(agent: Agent(id: AgentID("helper"), tokenID: "h2"), hash: hash)])
        #expect(helper.revokedTokens == ["h1"])
        #expect(configuration.agents.last?.tokens == [])
    }

    /// Everything that other machines could reach without protection is refused.
    @Test func beyondThisMachineEverythingIsNeeded() {
        func errors(_ changes: (old: String, new: String)...) -> [String] {
            let result = check(changes)
            #expect(result.configuration == nil)
            return result.problems.filter { $0.severity == .error }.map { "\($0.path): \($0.message)" }
        }
        let start = "listen: other machines can reach 192.0.2.1, so "
        let noToken = (old: #"{"id": "h2", "sha256": "\#(hashA)"}, "#, new: "")
        #expect(errors(noFiles) == [
            start + "\"certificate\" and \"privateKey\" are needed: tokens and mail never travel without TLS",
        ])
        #expect(errors(noNames) == [start + "\"names\" is needed: list the names that agents use for this machine"])
        #expect(errors((#"["Mail.example.com", "box.example.com"]"#, "[]")).count == 1)
        // The one that is left is revoked.
        #expect(errors(noToken) == [start + "at least one agent needs a token that isn't revoked"])
        #expect(errors(noFiles, noNames, noToken).count == 3)
        #expect(errors((#", "privateKey": "/tls/key.pem""#, "")) == ["listen: \"privateKey\" is missing: TLS needs both files"])
    }

    @Test(arguments: [
        ("127.0.0.1", "127.0.0.1", true), ("127.9.8.7", "127.9.8.7", true), ("::1", "::1", true), ("0:0:0:0:0:0:0:1", "::1", true),
        ("0.0.0.0", "0.0.0.0", false), ("::", "::", false), ("100.64.0.5", "100.64.0.5", false), ("128.0.0.1", "128.0.0.1", false),
        ("2001:DB8::1", "2001:db8::1", false), ("::ffff:127.0.0.1", "::ffff:127.0.0.1", false),
        ("localhost", nil, false), ("mail.example.com", nil, false), ("127.0.0.1:80", nil, false), ("[::1]", nil, false),
        ("127.1", nil, false), ("0177.0.0.1", nil, false), ("", nil, false), ("127.0.0.1\\u0000", nil, false), (" 127.0.0.1", nil, false),
    ] as [(String, String?, Bool)])
    func addresses(text: String, address: String?, isLoopback: Bool) {
        let listening = check([("192.0.2.1", text)]).configuration?.listening
        #expect(listening?.address == address && (listening?.isLoopback ?? false) == isLoopback)
        // Without TLS and names, only this machine is left.
        let bare = check([("192.0.2.1", text), noFiles, noNames])
        #expect((bare.configuration != nil) == isLoopback)
    }

    @Test(arguments: [
        ("8443", "65536", "listen.port", "1 to 65535"), ("8443", "-1", "listen.port", "1 to 65535"),
        (#""box.example.com""#, #""https://box.example.com""#, "listen.names[1]", "a name such as"),
        (#""box.example.com""#, #""box.example.com:8443""#, "listen.names[1]", "a name such as"),
        (#""box.example.com""#, #""*.example.com""#, "listen.names[1]", "a name such as"),
        (#""box.example.com""#, #""192.0.2.1""#, "listen.names[1]", "a name such as"),
        (#""cert.pem""#, #""""#, "listen.certificate", "empty"),
        (#""/tls/key.pem""#, #""-----BEGIN PRIVATE KEY----- hunter2""#, "listen.privateKey", "path of a file"),
        (#""port": 8443"#, #""port": 8443, "password": "hunter2""#, "listen.password", "don't belong"),
        (#""port": 8443"#, #""port": 8443, "tls": false"#, "listen.tls", "no such key"),
        // Tokens.
        (#""h1""#, #""h2""#, "agents.helper.tokens[1].id", "never used again"),
        (#""h2""#, #""h1""#, "agents.helper.tokens[1].id", "never used again"),
        (hashB, hashA, "agents.helper.tokens[1].sha256", "in the file already"),
        (hashA, String(repeating: "A", count: 64), "agents.helper.tokens[0].sha256", "lower case"),
        (hashA, "hunter2", "agents.helper.tokens[0].sha256", "64 hexadecimal digits"),
        (hashA, "pmail_hunter2", "agents.helper.tokens[0].sha256", "make a new one"),
        (#""h2""#, #""pmail_hunter2""#, "agents.helper.tokens[0].id", "make a new one"),
        (#""revoked": true"#, #""revoked": "hunter2""#, "agents.helper.tokens[1].revoked", "true or false"),
        (#""id": "h2", "#, "", "agents.helper.tokens[0]", "\"id\" is missing"),
        // In another agent.
        (#""second": {"roles": ["other"]"#, #""second": {"roles": ["other"], "tokens": [{"id": "h1", "sha256": "\#(String(repeating: "c", count: 64))"}]"#,
         "agents.second.tokens[0].id", "never used again"),
        (#""second": {"roles": ["other"]"#, #""second": {"roles": ["other"], "tokens": [{"id": "s1", "sha256": "\#(hashB)"}]"#,
         "agents.second.tokens[0].sha256", "one agent"),
    ] as [(String, String, String, String)])
    func mistakes(old: String, new: String, path: String, message: String) {
        let result = check([(old, new)])
        #expect(result.configuration == nil)
        #expect(result.problems.contains { $0.path == path && $0.message.contains(message) }, "\(result.problems)")
        #expect(!CheckReport(result).text.contains("hunter2"))
    }

    /// The mail system would take them for the same agent or account.
    @Test func namesThatAreEqualToSwiftAreRefused() {
        let agents = check([(#""helper""#, #""é""#), (#""second""#, #""e\u0301""#)])
        #expect(agents.configuration == nil && agents.problems.contains { $0.severity == .error && $0.message.contains("another agent") })
        let accounts = check([(#""accounts": {"work""#, #""accounts": {"é""#), (#""private": {"#, #""e\u0301": {"#)])
        #expect(accounts.problems.contains { $0.severity == .error && $0.message.contains("another account") })
    }

    @Test func tooManyTokens() {
        func tokens(_ count: Int) -> ConfigurationCheck {
            let list = (0..<count).map { number in
                let digits = String(number, radix: 16)
                return "{\"id\": \"t\(number)\", \"sha256\": \"\(String(repeating: "0", count: 64 - digits.count))\(digits)\"}"
            }
            return check([(#"{"id": "h2", "sha256": "\#(hashA)"}"#, list.joined(separator: ","))])
        }
        #expect(tokens(TokenRegistry.capacity).configuration != nil)
        #expect(tokens(TokenRegistry.capacity + 1).problems.contains { $0.message.contains("more than 1024 tokens") })
    }

    @Test func words() {
        let report = CheckReport(check()).text
        #expect(report.contains("""
            Listening
              Answers at 192.0.2.1, port 8443, with HTTPS.
              Other machines can connect.
              Every request needs the token of an agent.
              Agents have to use one of the names "mail.example.com", "box.example.com". Requests for any other are refused.
              The certificate is in "cert.pem", and its private key in "/tls/key.pem".

            """))
        #expect(report.contains("  Can connect with the token \"h2\".\n  Can't connect any more with the token \"h1\".\n"))
        #expect(report.contains("  Has no token that works, so it can't connect.\n"))
        #expect(!report.contains(hashA))
        #expect(CheckReport(check([("192.0.2.1", "0.0.0.0")])).text.contains("every network that this machine is in"))
        #expect(CheckReport(check([("192.0.2.1", "::1"), noNames])).text.contains("Only programs on this machine can connect."))
        let without = #""listen": {"address": "192.0.2.1", "port": 8443, "names": ["Mail.example.com", "box.example.com"],"#
            + "\n   " + #""certificate": "cert.pem", "privateKey": "/tls/key.pem"},"#
        #expect(CheckReport(check([(without, "")])).text.contains("no \"listen\", so photonmail serve can't use it yet"))
    }
}

/// What agents get from a configured PhotonMail, over in-memory transports.
@Suite(.timeLimit(.minutes(1))) struct ConfiguredMailTests {
    /// Sends one request on its own connection and gives the response.
    typealias Send = (_ request: String, _ headers: [String], _ info: ConnectionInfo) async throws -> String

    static func run(_ changes: [(old: String, new: String)] = [], _ body: (Send) async throws -> Void) async throws {
        let configuration = try #require(check(changes).configuration)
        let mail = try ConfiguredMail(configuration).mail
        let listener = InMemoryListener()
        let server = Server(listeners: [.byteStream(listener)], protocols: [HTTP1()]) {
            ListedNames(configuration.listening?.names ?? [])
            mail
            Elsewhere()
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await server.run() }
            defer { group.cancelAll() }
            _ = try await server.waitUntilRunning()
            try await body { request, headers, info in
                while true {
                    let client = await TestClient(listener, from: info)
                    let parts = request.components(separatedBy: "\n")
                    let text = (["\(parts[0]) HTTP/1.1"] + headers + ["Connection: close"]
                        + (parts.count > 1 ? ["Content-Type: application/json", "Content-Length: \(parts[1].utf8.count)"] : []))
                        .joined(separator: "\r\n") + "\r\n\r\n" + (parts.count > 1 ? parts[1] : "")
                    try await client.transport.send(ByteBuffer(bytes: text.utf8), endOfStream: false)
                    let response = try await client.read()
                    // The mail system starts a moment after the server.
                    guard response.hasPrefix("HTTP/1.1 503 ") else { return response }
                    try await pause()
                }
            }
            server.requestShutdown()
            try await group.waitForAll()
        }
    }

    @Test func onlyAListedNameAndAValidTokenAreAccepted() async throws {
        let (token, revoked) = (AgentToken.random(), AgentToken.random())
        try await Self.run([(hashA, token.hash.description), (hashB, revoked.hash.description)]) { (send: Send) async throws in
            let bearer = "Authorization: Bearer \(token.reveal())"
            let far = ConnectionInfo.from("192.0.2.7")
            func status(_ headers: [String], target: String = "/mail/status", from info: ConnectionInfo = far) async throws -> String {
                String(try await send("GET \(target)", headers, info).dropFirst(9).prefix(3))
            }
            for host in ["mail.example.com", "MAIL.example.com:8443", "box.example.com"] {
                #expect(try await status(["Host: \(host)", bearer]) == "200")
            }
            for host in [
                "localhost", "127.0.0.1", "[::1]:8443", "192.0.2.1", "example.com", "mail.example.com.", "xmail.example.com",
                "mail.example.com.evil.example", "mail.example.com:80x", "mail.example.co",
            ] {
                #expect(try await status(["Host: \(host)", bearer]) == "403", "\(host)")
                #expect(try await status(["Host: \(host)", bearer], from: .loopback) == "403", "\(host)")
            }
            #expect(try await status(["Host: mail.example.com", bearer], target: "http://localhost/mail/status") != "200")
            let host = "Host: mail.example.com"
            #expect(try await status([host, bearer, "Origin: https://mail.example.com"]) == "403")
            #expect(try await status([host, bearer, "X-Forwarded-For: 192.0.2.9"]) == "403")
            for headers in [[host], [host, "Authorization: Bearer \(revoked.reveal())"], [host, "Authorization: Bearer \(AgentToken.random().reveal())"]] {
                #expect(try await status(headers) == "401")
            }
        }
    }

    /// No invented mail under the name of a real account.
    @Test func anAccountSaysThatItIsNotConnected() async throws {
        let token = AgentToken.random()
        try await Self.run([(hashA, token.hash.description)]) { (send: Send) async throws in
            let headers = ["Host: mail.example.com", "Authorization: Bearer \(token.reveal())"]
            let far = ConnectionInfo.from("192.0.2.7")
            #expect(try await send("GET /mail/accounts", headers, far).hasSuffix(#"{"accounts":[{"name":"work"}]}"#))
            let hidden = try await send("POST /mail/accounts/private/commands/list_folders\n{}", headers, far)
            #expect(hidden.hasPrefix("HTTP/1.1 404 "))
            let demo = try await send("POST /mail/accounts/demo/commands/list_folders\n{}", headers, far)
            #expect(demo.hasPrefix("HTTP/1.1 404 "))

            let accepted = try await send("POST /mail/accounts/work/commands/list_folders\n{}", headers, far)
            #expect(accepted.hasPrefix("HTTP/1.1 202 "))
            let id = String(try #require(accepted.split(separator: "\"").first { $0.count == 64 }))
            var outcome = ""
            repeat { outcome = try await send("GET /mail/accounts/work/operations/\(id)", headers, far) } while outcome.hasPrefix("HTTP/1.1 404 ")
            #expect(outcome.contains(#""outcome":"not_done","reason":"refused""#) && outcome.contains("isn't connected to this account"), "\(outcome)")
        }
    }

    /// On loopback the usual names work, as without a configuration, and other machines still can't connect.
    @Test func loopbackWithoutNames() async throws {
        let token = AgentToken.random()
        try await Self.run([("192.0.2.1", "127.0.0.1"), noNames, (hashA, token.hash.description)]) { (send: Send) async throws in
            let bearer = "Authorization: Bearer \(token.reveal())"
            #expect(try await send("GET /mail/status", ["Host: localhost", bearer], .loopback).hasPrefix("HTTP/1.1 200 "))
            #expect(try await send("GET /mail/status", ["Host: example.com", bearer], .loopback).hasPrefix("HTTP/1.1 403 "))
            #expect(try await send("GET /mail/status", ["Host: localhost", bearer], .from("192.0.2.7")).hasPrefix("HTTP/1.1 403 "))
        }
    }
}
