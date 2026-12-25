import Foundation
import HTTPTestSupport
import Testing
@testable import PhotonMailCommand

/// A private folder in `$TMPDIR` with a configuration for two accounts, and a data folder.
private final class PasswordFolder: Sendable {
    let path = FileManager.default.temporaryDirectory.path + "/password-\(UUID().uuidString)"
    var configuration: String { path + "/c.json" }
    var passwords: String { path + "/data/passwords" }

    init() throws {
        for folder in [path, path + "/data"] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        try write(server: "example.com")
    }
    deinit { try? FileManager.default.removeItem(atPath: path) }

    func write(server: String) throws {
        func account(_ name: String) -> String {
            #""\#(name)": {"address": "\#(name)@example.com", "user": "me", "imap": {"server": "imap.\#(server)", "port": 993}, "smtp": {"server": "smtp.\#(server)", "port": 465}}"#
        }
        try Data("""
            {"version": 1, "groups": {}, "dataFolder": "\(path)/data", "listen": {"address": "127.0.0.1", "port": 0},
             "accounts": {\(account("work")), \(account("home"))}, "roles": {}, "agents": {}}
            """.utf8).write(to: URL(filePath: configuration))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configuration)
    }

    func stored() -> String { (try? String(contentsOfFile: passwords, encoding: .utf8)) ?? "" }

    /// The program with something else than nothing as its standard input.
    func start(_ arguments: [String], input: FileHandle) throws -> Running {
        let name = UUID().uuidString
        let outputs = ["out", "err"].map { "\(path)/\(name).\($0)" }
        let process = Process()
        process.executableURL = try program
        process.arguments = arguments
        process.standardInput = input
        for output in outputs { try #require(FileManager.default.createFile(atPath: output, contents: nil)) }
        process.standardOutput = try FileHandle(forWritingTo: URL(filePath: outputs[0]))
        process.standardError = try FileHandle(forWritingTo: URL(filePath: outputs[1]))
        try process.run()
        return Running(process: process, outputs: outputs)
    }

    /// The program with this standard input, which isn't a terminal.
    func run(_ arguments: [String], input: String) async throws -> Running {
        let file = "\(path)/\(UUID().uuidString).in"
        try Data(input.utf8).write(to: URL(filePath: file))
        let running = try start(arguments, input: try FileHandle(forReadingFrom: URL(filePath: file)))
        try await running.waitForEnd()
        return running
    }
}

private final class Running {
    let process: Process
    private let outputs: [String]

    init(process: Process, outputs: [String]) { (self.process, self.outputs) = (process, outputs) }
    deinit { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }

    var stdout: String { (try? String(contentsOfFile: outputs[0], encoding: .utf8)) ?? "" }
    var stderr: String { (try? String(contentsOfFile: outputs[1], encoding: .utf8)) ?? "" }
    var status: Int32 { process.terminationStatus }
    // These sleep, because it is another process that they wait for. Many tests that only yield keep every thread
    // busy, and then Foundation doesn't notice that a process has ended.
    func waitForEnd() async throws { while process.isRunning { try await Task.sleep(for: .milliseconds(5)) } }
    func waitForQuestion(_ text: String) async throws {
        while !stderr.contains(text), process.isRunning { try await Task.sleep(for: .milliseconds(5)) }
    }
}

/// A terminal of this test's own. The other end is held open too, so its settings stay.
private final class TestTerminal {
    private let person: Int32
    let program: FileHandle

    init() throws {
        #if canImport(Glibc)
        // Swift doesn't see glibc's `posix_openpt`.
        var (one, other): (Int32, Int32) = (-1, -1)
        try #require(openpty(&one, &other, nil, nil, nil) == 0)
        person = one
        #else
        person = posix_openpt(O_RDWR | O_NOCTTY)
        try #require(person >= 0 && grantpt(person) == 0 && unlockpt(person) == 0)
        let name = try #require(ptsname(person))
        let other = open(name, O_RDWR | O_NOCTTY)
        try #require(other >= 0)
        #endif
        program = FileHandle(fileDescriptor: other, closeOnDealloc: true)
        // Reading what the terminal shows must not wait.
        _ = fcntl(person, F_SETFL, O_NONBLOCK)
    }
    deinit { close(person) }

    var settings: tcflag_t {
        var settings = termios()
        tcgetattr(program.fileDescriptor, &settings)
        return settings.c_lflag
    }
    var showsWhatIsTyped: Bool { settings & tcflag_t(ECHO) != 0 }

    func type(_ text: String) { _ = Array(text.utf8).withUnsafeBytes { write(person, $0.baseAddress, $0.count) } }

    /// All that the terminal has shown since the last call.
    func shown() -> String {
        var bytes = [UInt8](repeating: 0, count: 4096)
        let count = read(person, &bytes, bytes.count)
        return String(decoding: bytes.prefix(max(0, count)), as: UTF8.self)
    }
}

@Suite(.timeLimit(.minutes(1))) struct PasswordCommandTests {
    @Test func aClientSecretIsStoredForItsProvider() async throws {
        let folder = try PasswordFolder()
        try Data("""
            {"version": 1, "groups": {}, "dataFolder": "\(folder.path)/data", "accounts": {}, "roles": {}, "agents": {},
             "listen": {"address": "127.0.0.1", "port": 8443, "names": ["mail.example.com"], "certificate": "c.pem", "privateKey": "k.pem"},
             "signIn": {"address": "https://mail.example.com:8443",
               "providers": {"home": {"issuer": "https://id.example.com", "clientID": "photonmail"}}}}
            """.utf8).write(to: URL(filePath: folder.configuration))
        let result = try await folder.run(["set-client-secret", "home", "--config", folder.configuration], input: "invented-secret\n")
        #expect(result.status == 0 && result.stdout.hasPrefix("Stored the client secret."), "\(result.stderr)")
        #expect(result.stderr == #"Provider "home": "https://id.example.com", where PhotonMail is the client "photonmail"."# + "\n")
        let stored = try String(contentsOfFile: folder.path + "/data/sign-in", encoding: .utf8)
        #expect(stored.contains(#""secret":"invented-secret""#) && !(result.stdout + result.stderr).contains("invented-secret"))

        let unknown = try await folder.run(["set-client-secret", "invented-secret", "--config", folder.configuration], input: "x")
        #expect(unknown.status == 1 && unknown.stderr.contains(#"It has "home""#) && !unknown.stderr.contains("invented-secret"))
    }

    @Test func fromStandardInput() async throws {
        let folder = try PasswordFolder()
        for (number, input) in ["hunter2", "hunter3\n", "hunter4\r\n"].enumerated() {
            let result = try await folder.run(["set-password", "work", "--config", folder.configuration], input: input)
            #expect(result.status == 0 && result.stdout.hasPrefix("Stored the password."), "\(result.stderr)")
            #expect(result.stderr == "Account \"work\": logs in as \"me\" at imap.example.com and smtp.example.com.\n")
            #expect(folder.stored().contains("\"hunter\(number + 2)\""))
            #expect(!(result.stdout + result.stderr).contains("hunter"))
        }
        let removed = try await folder.run(["remove-password", "work", "--config", folder.configuration], input: "")
        #expect(removed.status == 0 && removed.stdout.hasPrefix("Removed the password.") && !folder.stored().contains("hunter"))
        let again = try await folder.run(["remove-password", "work", "--config", folder.configuration], input: "")
        #expect(again.status == 1 && again.stderr.contains("no password is stored for an account with this name"))
    }

    @Test(arguments: ["", "\n", "hunter2\nhunter2\n", "hunter2\rhunter2", "hunter2\0", String(repeating: "hunter2", count: 200)])
    func whatCannotBeAPassword(input: String) async throws {
        let folder = try PasswordFolder()
        let result = try await folder.run(["set-password", "work", "--config", folder.configuration], input: input)
        #expect(result.status == 1 && result.stdout.isEmpty && result.stderr.contains("photonmail: no password was stored: "))
        #expect(!result.stderr.contains("hunter") && !FileManager.default.fileExists(atPath: folder.passwords))
    }

    /// Nobody is asked for a password that can't be stored. A password in the wrong place isn't repeated.
    @Test func mistakes() async throws {
        let folder = try PasswordFolder()
        let unknown = try await folder.run(["set-password", "hunter2", "--config", folder.configuration], input: "x")
        #expect(unknown.status == 1 && unknown.stderr.contains("It has \"work\", \"home\"") && !unknown.stderr.contains("hunter2"))
        let argument = try await folder.run(["set-password", "work", "hunter2"], input: "x")
        #expect(argument.status == 2 && argument.stderr.hasPrefix("usage:") && !argument.stderr.contains("hunter2"))
        let missing = try await folder.run(["set-password", "work", "--config", folder.path + "/none.json"], input: "x")
        #expect(missing.status == 1 && missing.stderr.contains("No such file"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path + "/data")
        let open = try await folder.run(["set-password", "work", "--config", folder.configuration], input: "x")
        #expect(open.status == 1 && open.stderr.contains("other users have access to the folder"))
        #expect(folder.stored() == "")
    }

    private static let question = "Password, which isn't shown: ", again = "The same again: "

    @Test func aTerminalDoesNotShowIt() async throws {
        let folder = try PasswordFolder(), terminal = try TestTerminal()
        let before = terminal.settings
        #expect(terminal.showsWhatIsTyped)
        for (second, isStored) in [("hunter3", false), ("hunter2", true)] {
            let child = try folder.start(["set-password", "work", "--config", folder.configuration], input: terminal.program)
            try await child.waitForQuestion(Self.question)
            #expect(!terminal.showsWhatIsTyped)
            terminal.type("hunter2\n")
            try await child.waitForQuestion(Self.again)
            #expect(!terminal.showsWhatIsTyped)
            terminal.type(second + "\n")
            try await child.waitForEnd()
            #expect(child.status == (isStored ? 0 : 1) && child.stderr.contains("aren't the same") == !isStored)
            #expect(folder.stored().contains("\"hunter2\"") == isStored)
            #expect(terminal.settings == before && !(terminal.shown() + child.stdout + child.stderr).contains("hunter"))
        }
    }

    /// Whatever ends the program, the terminal is as before.
    @Test(arguments: [SIGINT, SIGTERM, SIGHUP, SIGQUIT]) func aSignalTurnsTheEchoOnAgain(number: Int32) async throws {
        let folder = try PasswordFolder(), terminal = try TestTerminal()
        let before = terminal.settings
        let child = try folder.start(["set-password", "work", "--config", folder.configuration], input: terminal.program)
        try await child.waitForQuestion(Self.question)
        #expect(!terminal.showsWhatIsTyped)
        terminal.type("hunt")
        // It would leave the terminal quiet.
        kill(child.process.processIdentifier, SIGTSTP)
        kill(child.process.processIdentifier, number)
        try await child.waitForEnd()
        #expect(child.process.terminationReason == .uncaughtSignal && child.status == number)
        #expect(terminal.settings == before && folder.stored() == "")
    }

    /// Ctrl-D, and a line that is too long.
    @Test func aTerminalWithNothingUseful() async throws {
        for text in ["\u{4}", String(repeating: "h", count: 1001) + "\n"] {
            let folder = try PasswordFolder(), terminal = try TestTerminal()
            let before = terminal.settings
            let child = try folder.start(["set-password", "work", "--config", folder.configuration], input: terminal.program)
            try await child.waitForQuestion(Self.question)
            terminal.type(text)
            try await child.waitForEnd()
            #expect(child.status == 1 && terminal.settings == before && folder.stored() == "")
        }
    }

    // MARK: What the owner is told

    @Test func checkAndServeSayWhichPasswordsAreMissing() async throws {
        let folder = try PasswordFolder()
        #expect(try await folder.run(["set-password", "work", "--config", folder.configuration], input: "hunter2").status == 0)
        let missing = "No password is stored for it"
        let check = try await folder.run(["check", folder.configuration], input: "")
        #expect(check.status == 0 && check.stdout.components(separatedBy: missing).count == 2 && check.stdout.contains("A password is stored for it."))
        #expect(!check.stdout.contains("hunter2"))
        #expect(try await serve(folder) == #"photonmail: no password is stored for the account "home". Store it with photonmail set-password"# + "\n")

        try folder.write(server: "example.org")
        let moved = try await folder.run(["check", folder.configuration], input: "")
        #expect(moved.status == 0 && moved.stdout.contains("stored for other servers or another user name"))
        #expect(try await serve(folder).contains(#"the password of the account "work" is for other servers or another user name"#))

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: folder.passwords)
        let open = try await folder.run(["check", folder.configuration], input: "")
        #expect(open.status == 0 && open.stdout.contains("warning: No password can be used") && open.stdout.contains("try chmod 600"))
        #expect(try await serve(folder).contains("no account can be connected"))

        // Whoever may not look there is told so.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path + "/data")
        let blind = try await folder.run(["check", folder.configuration], input: "")
        #expect(blind.status == 1 && blind.stdout.contains("This check can't see whether a password is stored for it."))
    }

    /// What `serve` says on standard error when it starts. No agent asks for anything, so nothing is connected.
    private func serve(_ folder: PasswordFolder) async throws -> String {
        let child = try ChildProcess(executable: program, arguments: ["serve", "--config", folder.configuration])
        defer { child.kill() }
        _ = try await child.waitForLine { $0.hasPrefix("listening on 127.0.0.1:") ? true : nil }
        child.signal(SIGTERM)
        #expect(try await child.waitForExit(timeout: .seconds(5)) == 0)
        #expect(!(child.stdout + child.stderr).contains("hunter2"))
        return child.stderr
    }
}
