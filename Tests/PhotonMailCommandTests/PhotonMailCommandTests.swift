import AgentInterface
import Foundation
import HTTPCore
import HTTPTestSupport
import NetworkTransport
import PhotonMail
import Testing
@testable import PhotonMailCommand

/// The program that this build made, beside the test bundle.
var program: URL {
    get throws {
        var folder = Bundle(for: Marker.self).bundleURL
        // On Linux it is the folder of the program itself.
        while folder.path() != "/" {
            let program = folder.appending(path: "photonmail")
            if FileManager.default.isExecutableFile(atPath: program.path()) { return program }
            folder.deleteLastPathComponent()
        }
        throw CocoaError(.fileNoSuchFile)
    }
}
private final class Marker {}

extension ChildProcess {
    /// The header with the token that `photonmail serve` printed.
    fileprivate func authorization() async throws -> String {
        try await waitForLine { line in
            let label = "token for this run: "
            return line.hasPrefix(label) ? "Authorization: Bearer \(line.dropFirst(label.count))\r\n" : nil
        }
    }
}

@Test(arguments: [
    (["--version"], PhotonMailCommand.Command.version), (["serve", "--port", "0"], .serve(port: 0)),
    (["serve", "--port", "65535"], .serve(port: 65535)), (["serve", "--port", "65536"], nil), (["serve", "--port", "x"], nil),
    (["serve", "--socket", "/a/b"], .serveSocket(path: "/a/b")), (["serve", "--socket", ""], nil),
    (["serve", "--config", "/a/b.json"], .serveConfiguration(path: "/a/b.json")), (["serve", "--config", ""], nil), (["serve", "--config"], nil),
    (["serve", "--config", "/a/b.json", "--log", "/c/d.log"], .serveConfiguration(path: "/a/b.json", log: "/c/d.log")),
    (["serve", "--config", "/a/b.json", "--log", ""], nil), (["serve", "--config", "/a/b.json", "--log"], nil),
    (["serve", "--port", "0", "--log", "/c/d.log"], nil),
    // The configuration alone says where to answer.
    (["serve", "--config", "/a/b.json", "--port", "0"], nil), (["serve", "--address", "192.0.2.1", "--port", "0"], nil),
    (["check"], .check(path: "photonmail.json")), (["check", "/a/b.json"], .check(path: "/a/b.json")),
    (["create-ledger"], .createLedger(path: "photonmail.json")), (["create-ledger", "/a/b.json"], .createLedger(path: "/a/b.json")),
    (["create-ledger", "--force"], nil), (["create-ledger", ""], nil), (["create-ledger", "a", "b"], nil),
    (["set-password", "work"], .setPassword(account: "work", path: "photonmail.json")),
    (["set-password", "work", "--config", "/a/b.json"], .setPassword(account: "work", path: "/a/b.json")),
    (["remove-password", "work"], .removePassword(account: "work", path: "photonmail.json")),
    (["remove-password", "work", "--config", "/a/b.json"], .removePassword(account: "work", path: "/a/b.json")),
    (["set-client-secret", "home"], .setClientSecret(provider: "home", path: "photonmail.json")),
    (["set-client-secret", "home", "--config", "/a/b.json"], .setClientSecret(provider: "home", path: "/a/b.json")),
    (["set-client-secret"], nil), (["set-client-secret", "home", "invented"], nil),
    (["set-password"], nil), (["set-password", ""], nil), (["set-password", "--help"], nil), (["set-password", "work", "hunter2"], nil),
    (["set-password", "work", "--password", "hunter2"], nil), (["set-password", "work", "--config", ""], nil),
    (["token"], .token), (["token", "helper"], nil),
    (["check", "--help"], nil), (["check", ""], nil), (["check", "a", "b"], nil),
    (["serve"], nil), ([], nil), (["--nope"], nil), (["--version", "extra"], nil),
] as [([String], PhotonMailCommand.Command?)])
func readsArguments(arguments: [String], command: PhotonMailCommand.Command?) {
    #expect(PhotonMailCommand.Command(arguments) == command)
}

@Suite(.timeLimit(.minutes(1))) struct ProgramTests {
    @Test func printsItsVersionOrUsage() async throws {
        let version = try await ChildProcess.run(program, ["--version"])
        #expect(version.status == 0 && version.stdout == "photonmail \(PhotonMailVersion.current)\n")
        let nothing = try await ChildProcess.run(program, [])
        #expect(nothing.status == 2 && nothing.stderr.contains("usage:"))
    }

    /// The entry is one that a configuration accepts, and it belongs to the token.
    @Test func makesATokenAndShowsItOnce() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "pm-\(UInt32.random(in: 0 ... .max))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        var tokens: Set<String> = []
        for _ in 0..<2 {
            // In a folder of its own, to see that it writes nothing there.
            let result = try await ChildProcess.run(
                URL(filePath: "/bin/sh"), ["-c", "cd \"$1\" && \"$2\" token", "sh", folder.path(), try program.path()])
            #expect(result.status == 0 && result.stderr.isEmpty)
            let lines = result.stdout.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            let text = try #require(lines.first { $0.hasPrefix("pmail_") })
            let token = try #require(ByteBuffer(bytes: text.utf8).withReadableSpan { AgentToken($0) })
            #expect(result.stdout.components(separatedBy: "pmail_").count == 2 && result.stdout.contains("can't show it again"))
            let entry = try #require(lines.first { $0.hasPrefix("{") })
            let configuration = ConfigurationFile.check(Array("""
                {"version": 1, "groups": {}, "accounts": {}, "roles": {}, "agents": {"helper": {"roles": [], "tokens": [\(entry)]}}}
                """.utf8)).configuration
            #expect(configuration?.agents.first?.tokens.map(\.hash) == [token.hash])
            tokens.insert(text)
        }
        #expect(tokens.count == 2)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path()).isEmpty)
    }

    /// The real program on a real loopback port, stopped by each signal.
    @Test(arguments: [SIGINT, SIGTERM]) func servesOnLoopbackUntilASignal(number: Int32) async throws {
        let child = try ChildProcess(executable: program, arguments: ["serve", "--port", "0"])
        defer { child.kill() }
        let port = try await child.waitForLine { line in
            line.hasPrefix("listening on 127.0.0.1:") ? UInt16(line.split(separator: ":").last ?? "") : nil
        }

        let authorization = try await child.authorization()

        let events = try await BSDSocketTransport.connect(host: "127.0.0.1", port: port)
        try await events.send(ByteBuffer(bytes: "GET /mail/accounts/demo/events HTTP/1.1\r\nHost: localhost\r\n\(authorization)\r\n".utf8), endOfStream: false)
        var received = ByteBuffer()
        func text() -> String { received.readableView.string(in: received) }
        while !text().contains("event: opened") {
            let count = try await events.receive(into: &received, maxLength: 4096)
            try #require(count > 0, "\(text())")
        }

        child.signal(number)
        // The open stream ends instead of holding up the server.
        while try await events.receive(into: &received, maxLength: 4096) > 0 {}
        #expect(text().hasSuffix("0\r\n\r\n"))
        await events.close(.normal)
        #expect(try await child.waitForExit(timeout: .seconds(5)) == 0)
        // Printed once, and nowhere else.
        #expect(child.stdout.components(separatedBy: "pmail_").count == 2)
        #expect(!child.stderr.contains("pmail_"))
    }

    @Test func servesOnAUnixSocketInAPrivateFolder() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "pm-\(UInt32.random(in: 0 ... .max))")
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appending(path: "s").path()
        let child = try ChildProcess(executable: program, arguments: ["serve", "--socket", path])
        defer { child.kill() }
        _ = try await child.waitForLine { $0.hasPrefix("listening on unix:") ? true : nil }
        let mode = try FileManager.default.attributesOfItem(atPath: folder.path())[.posixPermissions] as? Int
        #expect(mode == 0o700)

        for (authorization, status) in [(try await child.authorization(), 200), ("", 401)] {
            let client = try await BSDSocketTransport.connect(unixPath: path)
            let request = "GET /mail/status HTTP/1.1\r\nHost: localhost\r\n\(authorization)Connection: close\r\n\r\n"
            try await client.send(ByteBuffer(bytes: request.utf8), endOfStream: false)
            var received = ByteBuffer()
            while try await client.receive(into: &received, maxLength: 4096) > 0 {}
            #expect(received.readableView.string(in: received).hasPrefix("HTTP/1.1 \(status) "))
            await client.close(.normal)
        }

        child.signal(SIGTERM)
        #expect(try await child.waitForExit(timeout: .seconds(5)) == 0)
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test func aFolderOthersCanOpenIsRefused() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "pm-\(UInt32.random(in: 0 ... .max))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appending(path: "s").path()
        for (mode, isAllowed) in [(0o755, false), (0o710, false), (0o701, false), (0o700, true)] {
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: folder.path())
            if isAllowed { try SocketFolder.prepare(for: path) } else {
                #expect(throws: SocketFolder.Problem.self) { try SocketFolder.prepare(for: path) }
            }
        }
        let link = folder.appending(path: "link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        #expect(throws: SocketFolder.Problem.self) { try SocketFolder.prepare(for: link.path() + "/s") }
        // Belongs to root.
        #expect(throws: SocketFolder.Problem.self) { try SocketFolder.prepare(for: "/s") }
    }

    #if canImport(Darwin)
    /// The mode doesn't show these.
    @Test func aSocketFolderWithAnAccessControlListIsRefused() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "pm-\(UInt32.random(in: 0 ... .max))").path()
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(atPath: folder) }
        for (entry, isAllowed) in [("everyone deny delete", true), ("everyone allow list", false)] {
            #expect(try await ChildProcess.run(URL(filePath: "/bin/chmod"), ["+a", entry, folder]).status == 0)
            if isAllowed { try SocketFolder.prepare(for: folder + "/s") } else {
                let error = #expect(throws: SocketFolder.Problem.self) { try SocketFolder.prepare(for: folder + "/s") }
                #expect(error?.description.contains("other users have access to the folder; try chmod 700, and chmod -N on macOS") == true)
            }
        }
    }
    #endif

    @Test func aPortInUseIsReported() async throws {
        let listener = try BSDSocketListener()
        let port = try await listener.start()
        let result = try await ChildProcess.run(program, ["serve", "--port", "\(port)"])
        #expect(result.status == 1 && result.stderr.hasPrefix("photonmail: "))
        await listener.close()
    }
}
