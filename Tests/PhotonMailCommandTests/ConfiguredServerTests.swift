import AgentInterface
import Foundation
import HTTP1
import HTTPCore
import HTTPServer
import HTTPTestSupport
import MailTestSupport
import NetworkTransport
import PhotonMail
import Synchronization
import Testing
@testable import PhotonMailCommand

private let mailName = "mail.example.com"
private let otherName = "other.example.com"

/// One of the certificates from scripts/make-test-ca.sh. Nothing trusts their CA, and nothing is ever
/// imported anywhere but in memory.
private struct TestCertificate: Sendable {
    let der: [UInt8]
    let certificatePEM: String
    let keyPEM: String

    private static let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private static let all = Task {
        let script = try await ChildProcess.run(
            URL(filePath: "/bin/sh"), [root.appending(path: "scripts/make-test-ca.sh").path()], mergeStandardError: true)
        try #require(script.status == 0, "make-test-ca.sh failed: \(script.stdout)")
        var found: [String: TestCertificate] = [:]
        for name in [mailName, otherName] {
            let file = root.appending(path: ".test-identity/mail/\(name)")
            // Only to standard output, so the key isn't in one more file.
            let key = try await ChildProcess.run(
                URL(filePath: "/usr/bin/env"),
                ["openssl", "pkcs12", "-in", file.path() + ".p12", "-passin", "pass:photonmail-test", "-nodes", "-nocerts"])
            try #require(key.status == 0 && key.stdout.contains("PRIVATE KEY"), "openssl failed: \(key.stderr)")
            let der = try Data(contentsOf: URL(filePath: file.path() + ".der"))
            let text = der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
            found[name] = TestCertificate(
                der: [UInt8](der), certificatePEM: "-----BEGIN CERTIFICATE-----\n\(text)\n-----END CERTIFICATE-----\n", keyPEM: key.stdout)
        }
        return found
    }

    static func named(_ name: String) async throws -> TestCertificate { try #require(try await all.value[name]) }
}

/// A private folder in `$TMPDIR` with a configuration, a certificate and its key.
private final class ServerFolder: Sendable {
    let path = FileManager.default.temporaryDirectory.path + "/serve-\(UUID().uuidString)"
    let token = AgentToken.random()
    let revoked = AgentToken.random()
    var configuration: String { path + "/c.json" }

    /// - Parameter listen: the members of `listen`.
    init(
        _ certificate: TestCertificate,
        listen: String = #""address": "127.0.0.1", "port": 0, "certificate": "cert.pem", "privateKey": "key.pem""#,
        tokens: String? = nil
    ) throws {
        try FileManager.default.createDirectory(
            atPath: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(
            atPath: path + "/files", withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try write(certificate.certificatePEM, to: "cert.pem", mode: 0o644)
        try write(certificate.keyPEM, to: "key.pem")
        let tokens = tokens ?? """
            {"id": "h2", "sha256": "\(token.hash)"}, {"id": "h1", "sha256": "\(revoked.hash)", "revoked": true}
            """
        try write("""
            {"version": 1, "groups": {}, "listen": {\(listen)}, "dataFolder": "\(path)/files",
             "accounts": {"work": {"address": "me@example.com", "user": "me",
               "imap": {"server": "imap.example.com", "port": 993}, "smtp": {"server": "smtp.example.com", "port": 465}}},
             "roles": {"reader": {"account": "work", "actions": ["headers"], "folders": "any", "people": "anyone", "age": {"days": 1}}},
             "agents": {"helper": {"roles": ["reader"], "tokens": [\(tokens)]}}}
            """, to: "c.json")
    }
    deinit { try? FileManager.default.removeItem(atPath: path) }

    func write(_ text: String, to name: String, mode: Int = 0o600) throws {
        try Data(text.utf8).write(to: URL(filePath: path + "/" + name))
        try setMode(mode, of: name)
    }

    func setMode(_ mode: Int, of name: String) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path + "/" + name)
    }

    func files(names: [String] = [], now: @escaping @Sendable () -> Date = { Date() }) -> CertificateFiles {
        CertificateFiles(.init(certificate: "cert.pem", privateKey: path + "/key.pem"), besides: configuration, names: names, now: now)
    }

    func problem(names: [String] = [], now: @escaping @Sendable () -> Date = { Date() }) async -> CertificateFiles.Problem? {
        do throws(CertificateFiles.Problem) {
            _ = try await files(names: names, now: now).load()
            return nil
        } catch {
            return error
        }
    }
}

// The tests that need this aren't built on Linux, because PhotonHTTP has a TLS client only where
// Network.framework is. docs/LINUX.md says how to check the same there by hand.
#if canImport(Network)
/// A connection with TLS over loopback. It accepts exactly one certificate, without asking the system.
private struct TLSClient {
    let transport: TCPTransport

    init(port: UInt16, expecting certificate: TestCertificate) async throws {
        transport = try await TCPTransport.connect(
            host: "127.0.0.1", port: port, tls: TLSClientConfiguration(pinnedCertificate: certificate.der, serverName: mailName))
    }

    /// The status of one request. The connection stays open.
    func status(_ path: String = "/mail/status", host: String = "localhost", token: AgentToken?) async throws -> String {
        let authorization = token.map { "Authorization: Bearer \($0.reveal())\r\n" } ?? ""
        try await transport.send(
            ByteBuffer(bytes: "GET \(path) HTTP/1.1\r\nHost: \(host)\r\n\(authorization)\r\n".utf8), endOfStream: false)
        var bytes = ByteBuffer()
        // The whole body too, or its rest would be in front of the next response.
        while true {
            let parts = bytes.readableView.string(in: bytes).components(separatedBy: "\r\n\r\n")
            let length = parts[0].lowercased().components(separatedBy: "\r\n")
                .first { $0.hasPrefix("content-length: ") }.flatMap { Int($0.dropFirst(16)) } ?? 0
            if parts.count > 1, parts[1].utf8.count >= length { return String(parts[0].dropFirst(9).prefix(3)) }
            let count = try await transport.receive(into: &bytes, maxLength: 4096)
            try #require(count > 0, "the connection ended")
        }
    }

    /// The same on a connection of its own.
    static func status(
        port: UInt16, expecting certificate: TestCertificate, _ path: String = "/mail/status", host: String = "localhost", token: AgentToken?
    ) async throws -> String {
        let client = try await TLSClient(port: port, expecting: certificate)
        let status = try await client.status(path, host: host, token: token)
        await client.transport.close(.normal)
        return status
    }
}
#endif

/// What the watcher said.
private final class Reports: Sendable {
    private let texts = Mutex<[String]>([])
    func add(_ text: String) { texts.withLock { $0.append(text) } }
    func take() -> [String] {
        texts.withLock { texts in
            defer { texts = [] }
            return texts
        }
    }
}

// MARK: Refusing to start

/// The program itself. 192.0.2.1 is an address for documentation that no machine has, so even a broken
/// check couldn't make these listen.
@Suite(.timeLimit(.minutes(1))) struct UnsafeStartTests {
    static let address = #""address": "192.0.2.1", "port": 0"#
    static let names = #", "names": ["mail.example.com"]"#
    static let files = #", "certificate": "cert.pem", "privateKey": "key.pem""#

    @Test(arguments: [
        (address + names, nil, "without TLS"), (address + files, nil, "\"names\" is needed"),
        (address + names + files, "", "needs a token"),
        (address + names + files, #"{"id": "h1", "sha256": "\#(String(repeating: "a", count: 64))", "revoked": true}"#, "needs a token"),
        (address, "", "without TLS"), (address + names + #", "certificate": "cert.pem""#, nil, "TLS needs both files"),
        (address + names + #", "certificate": "nothing.pem", "privateKey": "key.pem""#, nil, "nothing.pem\": can't open it"),
        (address + #", "names": ["wrong.example.com"]"# + files, nil, "isn't for the name \"wrong.example.com\""),
    ] as [(String, String?, String)])
    func isRefused(listen: String, tokens: String?, message: String) async throws {
        let folder = try ServerFolder(try await TestCertificate.named(mailName), listen: listen, tokens: tokens)
        try await Self.expectRefusal(folder, message)
    }

    private static func expectRefusal(_ folder: ServerFolder, _ message: String) async throws {
        let result = try await ChildProcess.run(program, ["serve", "--config", folder.configuration])
        #expect(result.status == 1 && result.stdout.isEmpty)
        #expect(result.stderr.hasPrefix("photonmail: ") && result.stderr.contains(message), "\(result.stderr)")
        #expect(!result.stderr.contains("pmail_"))
    }

    @Test(arguments: [0o640, 0o604, 0o644]) func aKeyThatOthersCanReadIsRefused(mode: Int) async throws {
        let folder = try ServerFolder(try await TestCertificate.named(mailName), listen: Self.address + Self.names + Self.files)
        try folder.setMode(mode, of: "key.pem")
        try await Self.expectRefusal(folder, "key.pem\": other users may read the file")
    }

    @Test func aFileWithoutListenIsRefused() async throws {
        let folder = try ServerFolder(try await TestCertificate.named(mailName))
        let text = try String(contentsOfFile: folder.configuration, encoding: .utf8)
        let start = try #require(text.range(of: "\"listen\"")), end = try #require(text.range(of: "},", range: start.upperBound..<text.endIndex))
        try folder.write(text.replacingCharacters(in: start.lowerBound..<end.upperBound, with: ""), to: "c.json")
        try await Self.expectRefusal(folder, "has no \"listen\"")
        try folder.setMode(0o620, of: "c.json")
        try await Self.expectRefusal(folder, "other users may write to the file")
    }

    @Test func aFolderForItsOwnFilesThatOthersCanEnterIsRefused() async throws {
        let folder = try ServerFolder(try await TestCertificate.named(mailName), listen: Self.address + Self.names + Self.files)
        let data = folder.path + "/files"
        try FileManager.default.removeItem(atPath: data)
        try await Self.expectRefusal(folder, "\"dataFolder\", \"\(data)\": there is no such folder")
        try FileManager.default.createDirectory(atPath: data, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        try await Self.expectRefusal(folder, "other users have access to the folder")
        try folder.setMode(0o700, of: "files")
        _ = try await ConfiguredServer.prepare(path: folder.configuration)
        #expect(try FileManager.default.contentsOfDirectory(atPath: data) == [])
    }

    /// A static build for Linux. It must never answer without TLS instead.
    @Test(arguments: [address + names + files, #""address": "127.0.0.1", "port": 0"# + files])
    func aBuildWithoutTLSRefusesACertificate(listen: String) async throws {
        let folder = try ServerFolder(try await TestCertificate.named(mailName), listen: listen)
        await #expect { _ = try await ConfiguredServer.prepare(path: folder.configuration, hasTLS: false) } throws: { error in
            "\(error)".contains("has no TLS")
        }
    }

    /// The refusals above aren't because everything is refused. This opens no socket.
    @Test func aSafeConfigurationIsAccepted() async throws {
        let folder = try ServerFolder(try await TestCertificate.named(mailName), listen: Self.address + Self.names + Self.files)
        let configured = try await ConfiguredServer.prepare(path: folder.configuration)
        #expect(!configured.listening.isLoopback && configured.listening.names == [mailName])
        #expect(configured.addressEnding == " with HTTPS" && !configured.announcement.contains("pmail_"))
    }
}

// MARK: Serving

@Suite(.timeLimit(.minutes(1))) struct ConfiguredServerTests {
    #if canImport(Network)
    /// The real program with TLS on a real loopback port.
    @Test func onlyValidTokensAndListedNamesOverTLS() async throws {
        let certificate = try await TestCertificate.named(mailName)
        let folder = try ServerFolder(
            certificate,
            listen: #""address": "127.0.0.1", "port": 0, "names": ["mail.example.com"], "certificate": "cert.pem", "privateKey": "key.pem""#)
        let child = try ChildProcess(executable: program, arguments: ["serve", "--config", folder.configuration])
        defer { child.kill() }
        let port = try await child.waitForLine { line in
            line.hasPrefix("listening on 127.0.0.1:") && line.hasSuffix(" with HTTPS")
                ? UInt16(line.dropLast(" with HTTPS".count).split(separator: ":").last ?? "") : nil
        }

        // The mail system starts a moment after the server.
        while try await TLSClient.status(port: port, expecting: certificate, host: mailName, token: folder.token) == "503" {
            try await pause()
        }
        for (host, token, status) in [
            ("mail.example.com:\(port)", folder.token, "200"), (mailName, nil, "401"), (mailName, .random(), "401"),
            (mailName, folder.revoked, "401"), ("localhost", folder.token, "403"), ("127.0.0.1", folder.token, "403"),
            (otherName, folder.token, "403"),
        ] as [(String, AgentToken?, String)] {
            #expect(try await TLSClient.status(port: port, expecting: certificate, host: host, token: token) == status, "\(host)")
        }

        // Without TLS there is no answer at all.
        let plain = try await BSDSocketTransport.connect(host: "127.0.0.1", port: port)
        try await plain.send(ByteBuffer(bytes: "GET /mail/status HTTP/1.1\r\nHost: \(mailName)\r\n\r\n".utf8), endOfStream: false)
        var received = ByteBuffer()
        while let count = try? await plain.receive(into: &received, maxLength: 4096), count > 0 {}
        #expect(!received.readableView.string(in: received).contains("HTTP/1.1"))
        await plain.close(.abort)

        child.signal(SIGTERM)
        #expect(try await child.waitForExit(timeout: .seconds(5)) == 0)
        for output in [child.stdout, child.stderr] {
            #expect(!output.contains("pmail_") && !output.contains(folder.token.hash.description) && !output.contains("PRIVATE KEY"))
        }
        #expect(child.stdout.contains("each account is connected when an agent first needs it") && child.stdout.contains("certificate valid until "))
    }

    /// The real program with only what the owner needs to find out who they are: no people and no accounts. The provider is never asked,
    /// because nothing here starts a sign-in.
    @Test func theServerForPeopleStartsBeforeThereAreAny() async throws {
        let certificate = try await TestCertificate.named(mailName)
        let folder = try ServerFolder(certificate)
        try folder.write("""
            {"version": 1, "groups": {}, "accounts": {}, "roles": {}, "dataFolder": "\(folder.path)/files",
             "listen": {"address": "127.0.0.1", "port": 0, "names": ["\(mailName)"], "certificate": "cert.pem", "privateKey": "key.pem"},
             "agents": {"helper": {"roles": [], "tokens": [{"id": "h2", "sha256": "\(folder.token.hash)"}]}},
             "signIn": {"address": "https://\(mailName):8443", "providers": {"home": {"issuer": "https://id.example.com", "clientID": "photonmail"}}}}
            """, to: "c.json")
        let child = try ChildProcess(executable: program, arguments: ["serve", "--config", folder.configuration])
        defer { child.kill() }
        let port = try await child.waitForLine { line in
            line.hasPrefix("listening on 127.0.0.1:") ? UInt16(line.dropLast(" with HTTPS".count).split(separator: ":").last ?? "") : nil
        }
        // 401 without a session, and 403 for a token, which no other path answers so.
        for (token, status) in [(nil, "401"), (folder.token, "403")] as [(AgentToken?, String)] {
            #expect(try await TLSClient.status(port: port, expecting: certificate, "/mail/people", host: mailName + ":8443", token: token) == status)
        }
        child.signal(SIGTERM)
        #expect(try await child.waitForExit(timeout: .seconds(5)) == 0)
        #expect(child.stdout.contains("people sign in at https://\(mailName):8443/mail/people\n") && child.stderr.isEmpty, "\(child.stderr)")
        let file = folder.path + "/files/sign-in"
        #expect(try FileManager.default.attributesOfItem(atPath: file)[.posixPermissions] as? Int == 0o600)
    }
    #endif

    @Test func loopbackWorksWithoutTLS() async throws {
        let folder = try ServerFolder(try await TestCertificate.named(mailName), listen: #""address": "127.0.0.1", "port": 0"#)
        let child = try ChildProcess(executable: program, arguments: ["serve", "--config", folder.configuration])
        defer { child.kill() }
        _ = try await child.waitForLine { $0.hasPrefix("listening on 127.0.0.1:") && !$0.contains("HTTPS") ? true : nil }
        #expect(!child.stdout.contains("token for this run"))
        child.signal(SIGTERM)
        #expect(try await child.waitForExit(timeout: .seconds(5)) == 0)
    }

    /// Agents would send their tokens to whoever has the port.
    @Test(arguments: ["", #", "certificate": "cert.pem", "privateKey": "key.pem""#]) func aPortInUseIsExplained(files: String) async throws {
        let listener = try BSDSocketListener()
        let port = try await listener.start()
        let folder = try ServerFolder(
            try await TestCertificate.named(mailName), listen: #""address": "127.0.0.1", "port": \#(port)"# + files)
        let result = try await ChildProcess.run(program, ["serve", "--config", folder.configuration])
        #expect(result.status == 1 && result.stdout.isEmpty)
        #expect(result.stderr.contains("port \(port) at 127.0.0.1 is in use") && result.stderr.contains("30 seconds"), "\(result.stderr)")
        await listener.close()
    }

    #if canImport(Network)
    /// Renewal while a connection stays open, first with files that can't be used. The clock is moved by hand.
    @Test func aRenewedCertificateIsUsedWithoutARestart() async throws {
        let (old, new) = (try await TestCertificate.named(mailName), try await TestCertificate.named(otherName))
        let folder = try ServerFolder(old)
        let configured = try await ConfiguredServer.prepare(path: folder.configuration)
        let server = Server(listeners: [try configured.makeListener()], protocols: [HTTP1()]) {
            configured.mail
            NotFoundHandler()
        }
        let clock = ManualClock()
        let reports = Reports()
        /// Lets the files be looked at once, and gives what was reported.
        func look() async throws -> [String] {
            try await clock.waitForSleeper(within: CertificateFiles.interval)
            clock.advance(by: CertificateFiles.interval)
            try await clock.waitForSleeper(within: CertificateFiles.interval)
            return reports.take()
        }

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await server.run() }
            group.addTask {
                await configured.watchCertificate(clock: clock) { reports.add($0) }
            }
            defer { group.cancelAll() }
            let port = try #require(try await server.waitUntilRunning().first?.port)
            while try await TLSClient.status(port: port, expecting: old, token: folder.token) == "503" { try await pause() }
            let open = try await TLSClient(port: port, expecting: old)
            #expect(try await open.status(token: folder.token) == "200")
            #expect(try await look() == [])

            /// The files can't be used: reported once, and the old certificate stays.
            func expectOld(_ message: String, sourceLocation: SourceLocation = #_sourceLocation) async throws {
                let reported = try await look()
                #expect(reported.count == 1 && reported.first?.contains(message) == true, "\(reported)", sourceLocation: sourceLocation)
                #expect(reported.first?.hasPrefix("the old certificate stays in use") == true, sourceLocation: sourceLocation)
                #expect(reported.first?.contains("hunter2") == false, sourceLocation: sourceLocation)
                #expect(try await look() == [], sourceLocation: sourceLocation)
                #expect(try await TLSClient.status(port: port, expecting: old, token: folder.token) == "200", sourceLocation: sourceLocation)
            }
            try folder.write("-----BEGIN CERTIFICATE-----\nhunter2\n-----END hunter2-----\n", to: "cert.pem")
            try await expectOld("there is no certificate in PEM form")
            // The certificate is replaced before its key.
            try folder.write(new.certificatePEM, to: "cert.pem")
            try await expectOld("doesn't belong to the first certificate")
            try folder.write("-----BEGIN PRIVATE KEY-----\nhunter2\n-----END PRIVATE KEY-----\n", to: "key.pem")
            try await expectOld("one private key in PEM form")
            try folder.write(new.keyPEM, to: "key.pem", mode: 0o640)
            try await expectOld("other users may read the file")
            try FileManager.default.removeItem(atPath: folder.path + "/key.pem")
            try await expectOld("can't open it")

            try folder.write(new.keyPEM, to: "key.pem")
            let reported = try await look()
            #expect(reported.count == 1 && reported.first?.hasPrefix("new connections use the new certificate") == true, "\(reported)")
            #expect(try await look() == [])
            #expect(try await TLSClient.status(port: port, expecting: new, token: folder.token) == "200")
            await #expect(throws: (any Error).self) { _ = try await TLSClient(port: port, expecting: old) }
            // It was never closed.
            #expect(try await open.status(token: folder.token) == "200")
            #expect(try await open.status(token: folder.revoked) == "401")
            await open.transport.close(.normal)
            server.requestShutdown()
        }
    }
    #endif
}

// MARK: A changed configuration

#if canImport(Network)
/// The file changes on the disk while the server runs. The clock is moved by hand.
@Suite(.timeLimit(.minutes(1))) struct ConfigurationReloadTests {
    /// What a test does with a running server.
    private struct Running {
        let folder: ServerFolder
        let original: String
        let port: UInt16
        let certificate: TestCertificate
        let clock: ManualClock
        let reports: Reports

        /// Lets the file be looked at once, and gives what was reported.
        func look() async throws -> [String] {
            try await clock.waitForSleeper(within: ConfiguredServer.reloadInterval)
            clock.advance(by: ConfiguredServer.reloadInterval)
            try await clock.waitForSleeper(within: ConfiguredServer.reloadInterval)
            return reports.take()
        }

        func status(_ token: AgentToken) async throws -> String {
            try await TLSClient.status(port: port, expecting: certificate, token: token)
        }

        /// Writes the original with `old` replaced.
        func write(replacing old: String, with new: String) throws {
            #expect(original.components(separatedBy: old).count == 2, "\(old)")
            try folder.write(original.replacingOccurrences(of: old, with: new), to: "c.json")
        }

        /// The file has a mistake or isn't safe: that is reported once, and the token works on.
        func expectNoChange(_ message: String, sourceLocation: SourceLocation = #_sourceLocation) async throws {
            let reported = try await look()
            #expect(reported.count == 1 && reported.first?.contains(message) == true, "\(reported)", sourceLocation: sourceLocation)
            #expect(reported.first?.contains("was applied, so tokens that it revokes still work: ") == true, sourceLocation: sourceLocation)
            for secret in ["pmail_", "hunter2", folder.token.hash.description] {
                #expect(reported.first?.contains(secret) == false, sourceLocation: sourceLocation)
            }
            #expect(try await look() == [], sourceLocation: sourceLocation)
            #expect(try await status(folder.token) == "200", sourceLocation: sourceLocation)
        }
    }

    private static func run(_ body: (Running) async throws -> Void) async throws {
        let certificate = try await TestCertificate.named(mailName)
        let folder = try ServerFolder(certificate)
        let server = try await ConfiguredServer.prepare(path: folder.configuration)
        let running = Server(listeners: [try server.makeListener()], protocols: [HTTP1()]) {
            server.mail
            NotFoundHandler()
        }
        let (clock, reports) = (ManualClock(), Reports())
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await running.run() }
            group.addTask { await server.watchConfiguration(clock: clock) { reports.add($0) } }
            defer { group.cancelAll() }
            let port = try #require(try await running.waitUntilRunning().first?.port)
            while try await TLSClient.status(port: port, expecting: certificate, token: folder.token) == "503" { try await pause() }
            try await body(Running(
                folder: folder, original: try String(contentsOfFile: folder.configuration, encoding: .utf8), port: port,
                certificate: certificate, clock: clock, reports: reports))
            running.requestShutdown()
        }
    }

    @Test func aRevokedTokenStopsWithoutARestart() async throws {
        try await Self.run { server in
            #expect(try await server.look() == [])
            let new = AgentToken.random()
            let entry = #"{"id": "h2", "sha256": "\#(server.folder.token.hash)"}"#
            try server.write(replacing: entry, with: entry.dropLast() + #", "revoked": true}, {"id": "h3", "sha256": "\#(new.hash)"}"#)
            // Not before the file was looked at.
            #expect(try await server.status(server.folder.token) == "200")
            #expect(try await server.look() == [#"the changed configuration is in use: revoked token: "h2"; new token: "h3""#])
            #expect(try await server.status(server.folder.token) == "401")
            #expect(try await server.status(new) == "200")
            #expect(try await server.look() == [])

            // The old file again. The old token can't come back, and the new one isn't in it.
            try server.folder.write(server.original, to: "c.json")
            let reported = try await server.look()
            #expect(reported.count == 1 && reported.first?.contains(#"the token "h2" was revoked or taken out since PhotonMail started"#) == true, "\(reported)")
            #expect(try await server.look() == [])
            #expect(reported.first?.contains(#"revoked token: "h3"; no token works now, so nobody can connect. Nothing else was applied"#) == true)
            for token in [server.folder.token, new] { #expect(try await server.status(token) == "401") }

            // Without a token that works, and then with one again.
            try server.write(replacing: entry, with: entry.dropLast() + #", "revoked": true}"#)
            #expect(try await server.look() == [
                "the changed configuration is in use: no token or role is different; no token works now, so nobody can connect",
            ])
            let next = AgentToken.random()
            try server.write(replacing: entry, with: #"{"id": "h4", "sha256": "\#(next.hash)"}"#)
            #expect(try await server.look() == [#"the changed configuration is in use: new token: "h4""#])
            #expect(try await server.status(next) == "200")
        }
    }

    @Test func aFileThatCannotBeUsedChangesNothing() async throws {
        try await Self.run { server in
            let hash = server.folder.token.hash.description
            let withoutToken = server.original.replacingOccurrences(of: hash, with: AgentToken.random().hash.description)
            // Half of a file, as an editor may leave it for a moment, and then nothing.
            try server.folder.write(String(withoutToken.prefix(withoutToken.count / 2)), to: "c.json")
            try await server.expectNoChange("the file ends too early")
            try server.folder.write("", to: "c.json")
            try await server.expectNoChange("the file ends too early")
            // The token itself by mistake.
            try server.write(replacing: hash, with: server.folder.token.reveal())
            try await server.expectNoChange("must be the SHA-256 of the token, not the token")
            try server.write(replacing: #""user": "me""#, with: #""user": "me", "password": "hunter2""#)
            try await server.expectNoChange("line ")
            try server.write(replacing: #""address": "127.0.0.1""#, with: #""address": "0.0.0.0""#)
            try await server.expectNoChange("\"names\" is needed")

            try server.folder.write(withoutToken, to: "c.json", mode: 0o620)
            try await server.expectNoChange("other users may write to the file")
            try FileManager.default.removeItem(atPath: server.folder.configuration)
            try await server.expectNoChange("can't open it")
            // Back again: nothing to say, and the next change counts.
            try server.write(replacing: #""address": "127.0.0.1""#, with: #""address": "0.0.0.0""#)
            #expect(try await server.look() == [])
            try server.folder.write(server.original, to: "c.json")
            #expect(try await server.look() == ["the changed configuration is in use: no token or role is different"])
            try server.folder.write(server.original.replacingOccurrences(of: #""id": "h2""#, with: #""id": "h2", "revoked": true"#), to: "c.json")
            #expect(try await server.look().count == 1)
            #expect(try await server.status(server.folder.token) == "401")
        }
    }

    /// With a mistake in the same file, the token works on. With a change that needs a restart, it doesn't.
    @Test func aRevokedTokenStopsAlsoIfARestartIsNeeded() async throws {
        try await Self.run { server in
            let new = AgentToken.random()
            let entry = #"{"id": "h2", "sha256": "\#(server.folder.token.hash)"}"#
            let tokens = entry.dropLast() + #", "revoked": true}, {"id": "h3", "sha256": "\#(new.hash)"}"#
            let good = server.original.replacingOccurrences(of: entry, with: tokens)
            try server.folder.write(good.replacingOccurrences(of: #""port": 0"#, with: #""port": "hunter2""#), to: "c.json")
            try await server.expectNoChange("listen.port: must be a number")

            try server.folder.write(good.replacingOccurrences(of: #""port": 0"#, with: #""port": 8443"#), to: "c.json")
            let reported = try await server.look()
            #expect(reported.count == 1)
            let report = try #require(reported.first)
            #expect(report.hasPrefix("the changed configuration \"") && report.hasSuffix(
                #"c.json" can't be used as a whole: revoked token: "h2"; no token works now, so nobody can connect. "#
                    + #"Nothing else was applied, also not the token "h3": these changes need a restart: listen.port"#), "\(report)")
            for secret in ["pmail_", server.folder.token.hash.description, new.hash.description] { #expect(!report.contains(secret)) }
            #expect(try await server.look() == [])
            for token in [server.folder.token, new] { #expect(try await server.status(token) == "401") }

            try server.folder.write(good, to: "c.json")
            #expect(try await server.look() == [#"the changed configuration is in use: new token: "h3""#])
            #expect(try await server.status(new) == "200")
            #expect(try await server.status(server.folder.token) == "401")
        }
    }

    /// A change just after the start would be missed otherwise until the next one. This one takes out the last
    /// token, for an address that other machines can reach. Nothing listens here.
    @Test func aChangeBeforeTheFirstLookIsSeen() async throws {
        let folder = try ServerFolder(
            try await TestCertificate.named(mailName), listen: UnsafeStartTests.address + UnsafeStartTests.names + UnsafeStartTests.files)
        let server = try await ConfiguredServer.prepare(path: folder.configuration)
        let text = try String(contentsOfFile: folder.configuration, encoding: .utf8)
        try folder.write(text.replacingOccurrences(of: #""id": "h2""#, with: #""id": "h2", "revoked": true"#), to: "c.json")
        let (clock, reports) = (ManualClock(), Reports())
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { await server.watchConfiguration(clock: clock) { reports.add($0) } }
            try await clock.waitForSleeper(within: ConfiguredServer.reloadInterval)
            clock.advance(by: ConfiguredServer.reloadInterval)
            try await clock.waitForSleeper(within: ConfiguredServer.reloadInterval)
            #expect(reports.take() == [#"the changed configuration is in use: revoked token: "h2"; no token works now, so nobody can connect"#])
            group.cancelAll()
        }
    }
}
#endif

// MARK: The files

@Suite(.timeLimit(.minutes(1))) struct CertificateFilesTests {
    @Test func filesThatBelongTogether() async throws {
        let certificate = try await TestCertificate.named(mailName)
        let folder = try ServerFolder(certificate)
        #expect(await folder.problem(names: [mailName]) == nil)
        let loaded = try await folder.files().load()
        #expect(loaded.identity.certificateDER == certificate.der)

        let path = folder.path + "/cert.pem"
        #expect(await folder.problem(names: [mailName, otherName]) == .certificate(path: path, .otherName(otherName)))
        #expect(await folder.problem { loaded.notAfter } == .certificate(path: path, .expired(loaded.notAfter)))
        #expect(await folder.problem { loaded.notAfter.addingTimeInterval(-1) } == nil)
        guard case .certificate(path, .notYetValid(_))? = await folder.problem(now: { Date(timeIntervalSince1970: 0) }) else {
            Issue.record("accepted before it is valid")
            return
        }
    }

    @Test func filesThatCannotBeUsed() async throws {
        let (one, other) = (try await TestCertificate.named(mailName), try await TestCertificate.named(otherName))
        let folder = try ServerFolder(one)
        let (certificate, key) = (folder.path + "/cert.pem", folder.path + "/key.pem")
        // Others may read the certificate, so a key must not be in it.
        try folder.write(one.certificatePEM + one.keyPEM, to: "cert.pem", mode: 0o644)
        #expect(await folder.problem() == .certificate(path: certificate, .keyInCertificateFile))
        // The issuer's certificate first.
        try folder.write(other.certificatePEM + one.certificatePEM, to: "cert.pem")
        #expect(await folder.problem() == .privateKey(path: key, .otherKey))
        for text in ["", "x", one.keyPEM.replacingOccurrences(of: "PRIVATE KEY", with: "X"), "-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n"] {
            try folder.write(text, to: "cert.pem")
            #expect(await folder.problem() == .certificate(path: certificate, .noCertificate))
        }
        try folder.write(one.certificatePEM, to: "cert.pem", mode: 0o664)
        #expect(await folder.problem() == .certificate(path: certificate, .file(.writableByOthers)))
        try folder.setMode(0o644, of: "cert.pem")
        for text in ["", one.certificatePEM, one.keyPEM.replacingOccurrences(of: "PRIVATE KEY", with: "ENCRYPTED PRIVATE KEY")] {
            try folder.write(text, to: "key.pem")
            #expect(await folder.problem() == .privateKey(path: key, .unusableKey))
        }
    }

    @Test(arguments: [
        ("mail.example.com", ["mail.example.com"], true), ("mail.example.com", ["x", "MAIL.example.com"], true),
        ("mail.example.com", ["*.example.com"], true), ("example.com", ["*.example.com"], false),
        ("a.mail.example.com", ["*.example.com"], false), ("mail.example.com", ["*.mail.example.com"], false),
        ("mail.example.com", ["example.com"], false), ("mail.example.com", ["*"], false), ("mail", ["*."], false),
        ("mail.example.com", [], false),
    ] as [(String, [String], Bool)])
    func namesOfACertificate(name: String, certificateNames: [String], isCovered: Bool) {
        #expect(CertificateFiles.isCovered(name, by: certificateNames) == isCovered)
    }
}
