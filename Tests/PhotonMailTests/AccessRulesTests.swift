import HTTPCore
import Testing
@testable import PhotonMail

@Suite(.timeLimit(.minutes(1))) struct AccessRulesTests {
    /// The status that `rules` lead to, for a request with only these headers.
    static func status(
        _ rules: AccessRules = AccessRules(), from info: ConnectionInfo = .loopback, target: String = "/mail/status",
        headers: [String] = ["Host: localhost"]
    ) async throws -> String {
        var status = ""
        try await MailServer.run(access: rules) { mail in
            let client = await mail.connect(from: info)
            let text = (["GET \(target) HTTP/1.1"] + headers + [mail.authorization, "Connection: close", "", ""]).joined(separator: "\r\n")
            try await client.transport.send(ByteBuffer(bytes: text.utf8), endOfStream: false)
            let response = try await client.read()
            status = String(response.dropFirst(9).prefix(3))
            if status == "403" {
                // The same response whatever the reason, apart from the date.
                let lines = response.lowercased().split(separator: "\r\n").filter { !$0.hasPrefix("date:") }
                #expect(Set(lines) == [
                    "http/1.1 403 forbidden", "cache-control: no-store", "x-content-type-options: nosniff",
                    "content-length: 0", "connection: close",
                ])
            }
        }
        return status
    }

    @Test(arguments: [
        ("127.0.0.1", true), ("127.8.9.10", true), ("::1", true), ("::ffff:127.0.0.1", true),
        ("192.0.2.1", false), ("10.0.0.1", false), ("128.0.0.1", false), ("::ffff:192.0.2.1", false), ("2001:db8::1", false),
        ("127.example.com", false), ("127.0.0.1.example.com", false), ("127.0.1", false), ("127.0.0.256", false), ("", false),
    ])
    func onlyThisMachineConnects(host: String, isAllowed: Bool) async throws {
        #expect(try await Self.status(from: .from(host)) == (isAllowed ? "200" : "403"))
        var rules = AccessRules()
        rules.allowsRemoteConnections = true
        #expect(try await Self.status(rules, from: .from(host)) == "200")
    }

    @Test func anUnknownConnectionIsRefused() async throws {
        #expect(try await Self.status(from: ConnectionInfo()) == "403")
    }

    @Test func unixSocketsNeedAnAllowedUser() async throws {
        func info(_ uid: UInt32?) -> ConnectionInfo {
            ConnectionInfo(
                localAddress: TransportAddress(unixPath: "/s"), peerCredentials: uid.map { PeerCredentials(uid: $0, gid: 0) })
        }
        var rules = AccessRules()
        let own = try #require(rules.userIDs.first)
        #expect(try await Self.status(from: info(own)) == "200")
        #expect(try await Self.status(from: info(own + 1)) == "403")
        #expect(try await Self.status(from: info(nil)) == "403")
        rules.userIDs = [own + 1]
        // Allowing the network doesn't open the socket.
        rules.allowsRemoteConnections = true
        #expect(try await Self.status(rules, from: info(own + 1)) == "200")
        #expect(try await Self.status(rules, from: info(own)) == "403")
        #expect(try await Self.status(rules, from: info(nil)) == "403")
    }

    @Test(arguments: [
        ("localhost", true), ("LocalHost:8025", true), ("127.0.0.1:1", true), ("127.1.2.3", true), ("[::1]", true), ("[::1]:80", true),
        ("mail.test", true), ("Mail.Test:80", true),
        ("example.com", false), ("localhost.example.com", false), ("localhost.", false), ("xlocalhost", false),
        ("127.0.0.1.example.com", false), ("127.1", false), ("0177.0.0.1", false), ("127.00.0.1", false), ("0.0.0.0", false),
        ("[::1]x", false), ("::1", false), ("[::2]", false), ("mail.test.example.com", false),
    ])
    func onlyLocalNamesAreAnswered(host: String, isAllowed: Bool) async throws {
        var rules = AccessRules()
        rules.hostNames = ["mail.test"]
        #expect(try await Self.status(rules, headers: ["Host: \(host)"]) == (isAllowed ? "200" : "403"))
    }

    /// The request line can name a host too, and it must not hide a different one in the header.
    @Test(arguments: [("localhost", "localhost", true), ("localhost", "example.com", false), ("example.com", "localhost", false)])
    func bothPlacesForTheHostAreChecked(target: String, header: String, isAllowed: Bool) async throws {
        let status = try await Self.status(target: "http://\(target)/mail/status", headers: ["Host: \(header)"])
        #expect(isAllowed ? status == "200" : status != "200")
    }

    @Test(arguments: [
        ("https://mail.example.com", true), ("https://MAIL.example.com", false), ("http://mail.example.com", false),
        ("https://mail.example.com:444", false), ("http://localhost", false), ("null", false), ("", false),
    ])
    func onlyConfiguredWebPagesAreAnswered(origin: String, isAllowed: Bool) async throws {
        let headers = ["Host: localhost", "Origin: \(origin)"]
        #expect(try await Self.status(headers: headers) == "403")
        var rules = AccessRules()
        rules.origins = ["https://mail.example.com"]
        #expect(try await Self.status(rules, headers: headers) == (isAllowed ? "200" : "403"))
        #expect(try await Self.status(rules, headers: headers + ["Origin: https://example.org"]) != "200")
    }

    @Test(arguments: ["Forwarded: for=192.0.2.1", "X-Forwarded-For: 127.0.0.1", "x-forwarded-for:", "X-Forwarded-Host: a", "X-Forwarded-Proto: https", "Via: 1.1 a"])
    func proxiesAreRefused(header: String) async throws {
        #expect(try await Self.status(headers: ["Host: localhost", header]) == "403")
        var rules = AccessRules()
        rules.allowsProxies = true
        #expect(try await Self.status(rules, headers: ["Host: localhost", header]) == "200")
    }

    @Test func everyPathOfPhotonMailIsRefusedAlikeAndOthersAreNotTouched() async throws {
        for path in ["/mail", "/mail/test", "/mail/events", "/mail/unknown"] {
            #expect(try await Self.status(from: .from("192.0.2.1"), target: path) == "403")
        }
        #expect(try await Self.status(from: .from("192.0.2.1"), target: "/other", headers: ["Host: example.com", "Via: 1.1 a"]) == "200")
    }

    /// The answer comes although the body never does. The body is large, because PhotonHTTP reads up
    /// to 64 KiB that a handler left, so that it can keep the connection.
    @Test func refusalDoesNotReadTheBody() async throws {
        try await MailServer.run { mail in
            let client = await mail.connect(from: .from("192.0.2.1"))
            try await client.send("POST", "/mail/test", headers: ["Content-Length: 1000000"])
            let response = try await client.read { $0.contains("\r\n\r\n") }
            #expect(response.hasPrefix("HTTP/1.1 403 "))
            await client.transport.close(.abort)
        }
    }
}
