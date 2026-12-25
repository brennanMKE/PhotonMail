import AgentInterface
import Foundation
import HTTPCore
import HTTPTestSupport
import IMAP
import MailTestSupport
import MailTransport
import NetworkTransport
import PhotonMail
import Synchronization
import Testing
@testable import PhotonMailCommand

/// A private folder in `$TMPDIR` with a configuration whose role may send, and a data folder.
private final class AccountFolder: Sendable {
    let path = FileManager.default.temporaryDirectory.path + "/accounts-\(UUID().uuidString)"
    let token = AgentToken.random()
    var configuration: String { path + "/c.json" }
    var data: String { path + "/data" }
    var ledger: String { data + "/ledger/ledger" }

    /// - Parameter sends: Without it, the role may only list mail, and there is no data folder in the file.
    init(sends: Bool = true) throws {
        for folder in [path, path + "/data"] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        let send = #", "send": {"recipients": ["bob@example.com"], "approval": "never", "replyOnly": false}"#
        let text = """
            {"version": 1, "groups": {}, "listen": {"address": "127.0.0.1", "port": 0}, \(sends ? "\"dataFolder\": \"\(path)/data\"," : "")
             "accounts": {"work": {"address": "me@example.com", "user": "me", "recipientsPerDay": 5,
               "imap": {"server": "imap.example.com", "port": 993}, "smtp": {"server": "smtp.example.com", "port": 465}}},
             "roles": {"r": {"account": "work", "actions": ["headers"\(sends ? ", \"send\"" : "")], "folders": "any", "people": "anyone",
               "age": "any"\(sends ? send : "")}},
             "agents": {"helper": {"roles": ["r"], "tokens": [{"id": "h1", "sha256": "\(token.hash)"}]}}}
            """
        try Data(text.utf8).write(to: URL(filePath: configuration))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configuration)
    }
    deinit { try? FileManager.default.removeItem(atPath: path) }

    func createLedger() async throws -> ChildProcess.Output { try await ChildProcess.run(program, ["create-ledger", configuration]) }
    func files() throws -> [String] { try FileManager.default.subpathsOfDirectory(atPath: data).sorted() }
    func mode(_ path: String) throws -> Int? { try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int }
}

private struct FixedPassword: PasswordSource {
    func password(for account: MailConfiguration.Account) async throws(PasswordProblem) -> String { "hunter2" }
}

// MARK: The ledger

@Suite(.timeLimit(.minutes(1))) struct CreateLedgerTests {
    @Test func theFirstOneIsMadeAndNeverReplaced() async throws {
        let folder = try AccountFolder()
        let made = try await folder.createLedger()
        #expect(made.status == 0 && made.stderr.isEmpty, "\(made.stderr)")
        #expect(made.stdout.contains("It knows of no mail that was sent.") && made.stdout.contains("every limit starts at zero"))
        #expect(try folder.files() == ["ledger", "ledger/ledger"])
        #expect(try folder.mode(folder.data + "/ledger") == 0o700 && folder.mode(folder.ledger) == 0o600)

        // Neither a good one nor a damaged or empty one, nor a link.
        let first = try Data(contentsOf: URL(filePath: folder.ledger))
        for content in [first, Data("damaged".utf8), Data()] {
            try content.write(to: URL(filePath: folder.ledger))
            let again = try await folder.createLedger()
            #expect(again.status == 1 && again.stdout.isEmpty)
            #expect(again.stderr.hasPrefix("photonmail: no ledger was made: ") && again.stderr.contains("there is one already"), "\(again.stderr)")
            #expect(try Data(contentsOf: URL(filePath: folder.ledger)) == content)
        }
        try FileManager.default.removeItem(atPath: folder.ledger)
        try FileManager.default.createSymbolicLink(atPath: folder.ledger, withDestinationPath: "/nowhere")
        #expect(try await folder.createLedger().status == 1)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: folder.ledger) == "/nowhere")
    }

    @Test func aFolderThatCannotBeUsedIsRefused() async throws {
        let folder = try AccountFolder()
        try FileManager.default.setAttributes([.posixPermissions: 0o750], ofItemAtPath: folder.data)
        let open = try await folder.createLedger()
        #expect(open.status == 1 && open.stderr.contains("other users have access to the folder"))
        #expect(try folder.files() == [])
        try FileManager.default.removeItem(atPath: folder.data)
        #expect(try await folder.createLedger().status == 1)
        #expect(!FileManager.default.fileExists(atPath: folder.data))

        let none = try await AccountFolder(sends: false).createLedger()
        #expect(none.status == 1 && none.stderr.contains("has no \"dataFolder\""))
    }

    /// Another process has it, as a running PhotonMail does.
    @Test func aLedgerInUseIsLeftAlone() async throws {
        let folder = try AccountFolder()
        try FileManager.default.createDirectory(
            atPath: folder.data + "/ledger", withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let file = open(folder.data + "/ledger", O_RDONLY)
        defer { close(file) }
        try #require(flock(file, LOCK_EX | LOCK_NB) == 0)
        let result = try await folder.createLedger()
        #expect(result.status == 1 && result.stderr.contains("another PhotonMail has it"))
        #expect(try folder.files() == ["ledger"])
    }
}

// MARK: Serving

@Suite(.timeLimit(.minutes(1))) struct ServingAccountsTests {
    enum Ledger: CaseIterable { case good, missing, damaged, inUse }

    /// The real program. No password is stored, and it says so. A ledger that can't be used is reported, and none is made.
    @Test(arguments: Ledger.allCases) func theStateOfTheLedgerIsReportedAtTheStart(ledger: Ledger) async throws {
        let folder = try AccountFolder()
        var file: Int32 = -1
        defer { if file >= 0 { close(file) } }
        if ledger != .missing { #expect(try await folder.createLedger().status == 0) }
        switch ledger {
        case .good, .missing: break
        case .damaged: try Data("damaged\n".utf8).write(to: URL(filePath: folder.ledger))
        case .inUse:
            file = open(folder.data + "/ledger", O_RDONLY)
            try #require(flock(file, LOCK_EX | LOCK_NB) == 0)
        }
        let before = try folder.files()
        let content = try? Data(contentsOf: URL(filePath: folder.ledger))

        let child = try ChildProcess(executable: program, arguments: ["serve", "--config", folder.configuration])
        defer { child.kill() }
        _ = try await child.waitForLine { $0.hasPrefix("listening on 127.0.0.1:") ? true : nil }
        child.signal(SIGTERM)
        #expect(try await child.waitForExit(timeout: .seconds(5)) == 0)

        let words: String? = switch ledger {
        case .good: nil
        case .missing: "it is missing. If PhotonMail never sent mail, make the first one with photonmail create-ledger"
        case .damaged: "it is damaged, and stays as it is"
        case .inUse: "another PhotonMail has it"
        }
        let password = #"photonmail: no password is stored for the account "work". Store it with photonmail set-password"# + "\n"
        #expect(child.stderr.hasSuffix(password))
        if let words {
            #expect(child.stderr.hasPrefix("photonmail: no mail can be sent, because of the send ledger in ") && child.stderr.contains(words), "\(child.stderr)")
            #expect(child.stderr.components(separatedBy: "send ledger").count == 2)
        } else {
            #expect(child.stderr == password)
        }
        #expect(child.stdout.components(separatedBy: "each account is connected when an agent first needs it").count == 2)
        #expect(try folder.files() == before)
        // A good one is in use, so its time may be written down.
        if ledger != .good { #expect((try? Data(contentsOf: URL(filePath: folder.ledger))) == content) }
    }

    /// With real connectors, which nothing uses here.
    @Test func aSourceOfPasswordsConnectsTheAccounts() async throws {
        let connecting = ConfiguredServer.connecting(with: { _ in FixedPassword() }, report: { _ in })
        let folder = try AccountFolder()
        let server = try await ConfiguredServer.prepare(path: folder.configuration, connecting: connecting)
        #expect(server.configured.isConnected && !server.announcement.contains("no mailbox"))
        #expect(server.problems.count == 2 && server.problems[0].contains("it is missing"))

        let without = try AccountFolder(sends: false)
        let error = await #expect(throws: ConfiguredServer.Refusal.self) {
            _ = try await ConfiguredServer.prepare(path: without.configuration, connecting: connecting)
        }
        #expect(error?.description.contains("\"dataFolder\" is missing: PhotonMail writes there what agents do") == true)
    }

    @Test func theNamesOfAMailServersCertificate() async throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let script = try await ChildProcess.run(URL(filePath: "/bin/sh"), [root.appending(path: "scripts/make-test-ca.sh").path()])
        try #require(script.status == 0)
        let certificate = [UInt8](try Data(contentsOf: root.appending(path: ".test-identity/mail/mail.example.com.der")))
        #expect(CertificateFiles.isCertificate(certificate, for: "mail.example.com") && CertificateFiles.isCertificate(certificate, for: "MAIL.example.com"))
        #expect(!CertificateFiles.isCertificate(certificate, for: "other.example.com") && !CertificateFiles.isCertificate([], for: "mail.example.com"))
    }

    /// The program's own way to serve, in this process, because only here it can have a password. SIGTERM comes while
    /// the server has the message and hasn't answered.
    @Test func aSignalLetsAMessageOnItsWayFinish() async throws {
        let folder = try AccountFolder()
        #expect(try await folder.createLedger().status == 0)
        let smtp = HeldSubmissionServer()
        let configured = try await ConfiguredServer.prepare(path: folder.configuration) { (configuration) async throws(ConfiguredMail.StartProblem) in
            try await ConfiguredMail.connected(
                configuration, passwords: FixedPassword(), clock: ContinuousClock(), now: { Int64(time(nil)) }, report: { _ in }
            ) { _ in smtp }
        }
        #expect(configured.problems.count == 1 && configured.problems[0].hasPrefix("no password is stored"))
        let ports = BoundedAsyncQueue<UInt16>(capacity: 1)
        func audit() -> String { (try? String(contentsOfFile: folder.data + "/audit.jsonl", encoding: .utf8)) ?? "" }

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await smtp.run() }
            group.addTask {
                try await PhotonMailCommand.serve(configured, report: { _ in }) { line in
                    if let port = line.split(separator: ":").last.flatMap({ UInt16($0.prefix { $0.isNumber }) }) { _ = ports.trySend(port) }
                }
            }
            defer { group.cancelAll() }
            let port = try #require(await ports.next())
            let body = #"{"to":["bob@example.com"],"subject":"Boat","text":"Hello"}"#
            while try await Self.post(port, folder.token, body) == "503" { try await pause() }
            try await smtp.waitUntilHolding()

            // The handler is there since before the server listened.
            kill(getpid(), SIGTERM)
            while (try? await Self.post(port, folder.token, body)) != nil { try await pause() }
            #expect(!audit().contains(#""result":"done""#))
            smtp.release()
            try await group.waitForAll()
        }
        #expect(audit().contains(#""result":"done""#) && !audit().contains("hunter2"))
    }

    /// The status, or an error if nobody answers.
    private static func post(_ port: UInt16, _ token: AgentToken, _ body: String) async throws -> String {
        struct NoAnswer: Error {}
        let client = try await BSDSocketTransport.connect(host: "127.0.0.1", port: port)
        let request = """
            POST /mail/accounts/work/commands/submit_message HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer \(token.reveal())\r\n\
            Idempotency-Key: k\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)
            """
        try await client.send(ByteBuffer(bytes: request.utf8), endOfStream: false)
        var received = ByteBuffer()
        while try await client.receive(into: &received, maxLength: 4096) > 0 {}
        await client.close(.normal)
        let text = received.readableView.string(in: received)
        guard text.hasPrefix("HTTP/1.1 ") else { throw NoAnswer() }
        return String(text.dropFirst(9).prefix(3))
    }
}

/// An SMTP server in memory for one message. It answers the message only after ``release()``.
private final class HeldSubmissionServer: MailConnector {
    private let connection = TestConnection()
    private let isHolding = Atomic(false)
    private let gate = BoundedAsyncQueue<Void>(capacity: 1)

    func connect() async throws -> TestConnection.Client { connection.client }
    func release() { _ = gate.trySend(()) }
    func waitUntilHolding() async throws { while !isHolding.load(ordering: .relaxed) { try await pause() } }

    func run() async throws {
        var buffer = ByteBuffer()
        func wait(for end: String) async throws {
            while !buffer.readableView.string(in: buffer).hasSuffix(end) {
                guard try await connection.server.receive(into: &buffer, maxLength: 65_536) > 0 else { return }
            }
        }
        func say(_ text: String) async throws { try await connection.server.send(ByteBuffer(bytes: (text + "\r\n").utf8), endOfStream: false) }
        try await say("220 ready")
        for answer in ["250-smtp.example.com\r\n250 AUTH PLAIN", "235 in", "250 ok", "250 ok", "354 go"] {
            try await wait(for: "\r\n")
            buffer = ByteBuffer()
            try await say(answer)
        }
        try await wait(for: "\r\n.\r\n")
        isHolding.store(true, ordering: .relaxed)
        _ = await gate.next()
        try await say("250 queued")
        buffer = ByteBuffer()
        try await wait(for: "QUIT\r\n")
        try await say("221 bye")
        await connection.server.close(.normal)
    }
}
