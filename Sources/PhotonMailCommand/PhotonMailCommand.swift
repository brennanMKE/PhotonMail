import HTTP1
import HTTPCore
import HTTPServer
import NetworkTransport
import PhotonMail

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The `photonmail` command.
@main
struct PhotonMailCommand {
    enum Command: Equatable {
        case version
        case serve(port: UInt16)
        case serveSocket(path: String)
        case serveConfiguration(path: String, log: String? = nil)
        case check(path: String)
        case createLedger(path: String)
        case setPassword(account: String, path: String)
        case removePassword(account: String, path: String)
        case setClientSecret(provider: String, path: String)
        case token

        /// Returns `nil` for arguments that aren't a command.
        init?(_ arguments: [String]) {
            switch arguments.count {
            case 1 where arguments == ["--version"]:
                self = .version
            case 3 where arguments[0] == "serve" && arguments[1] == "--port":
                guard let port = UInt16(arguments[2]) else { return nil }
                self = .serve(port: port)
            case 3 where arguments[0] == "serve" && arguments[1] == "--socket" && !arguments[2].isEmpty:
                self = .serveSocket(path: arguments[2])
            case 3 where arguments[0] == "serve" && arguments[1] == "--config" && !arguments[2].isEmpty:
                self = .serveConfiguration(path: arguments[2])
            case 5 where arguments[0] == "serve" && arguments[1] == "--config" && !arguments[2].isEmpty && arguments[3] == "--log"
                && !arguments[4].isEmpty:
                self = .serveConfiguration(path: arguments[2], log: arguments[4])
            case 1 where arguments == ["check"]:
                self = .check(path: CheckCommand.defaultPath)
            case 2 where arguments[0] == "check" && !arguments[1].isEmpty && !arguments[1].hasPrefix("-"):
                self = .check(path: arguments[1])
            case 1 where arguments == ["create-ledger"]:
                self = .createLedger(path: CheckCommand.defaultPath)
            case 2 where arguments[0] == "create-ledger" && !arguments[1].isEmpty && !arguments[1].hasPrefix("-"):
                self = .createLedger(path: arguments[1])
            // The path has a name of its own, so that a password after the account is an error and isn't taken for a path.
            case 2 where Self.secretCommands.contains(arguments[0]) && Self.isName(arguments[1]):
                self = Self.password(arguments[0], arguments[1], CheckCommand.defaultPath)
            case 4 where Self.secretCommands.contains(arguments[0]) && Self.isName(arguments[1]) && arguments[2] == "--config"
                && !arguments[3].isEmpty:
                self = Self.password(arguments[0], arguments[1], arguments[3])
            case 1 where arguments == ["token"]:
                self = .token
            default:
                return nil
            }
        }

        private static func isName(_ argument: String) -> Bool { !argument.isEmpty && !argument.hasPrefix("-") }

        private static let secretCommands = ["set-password", "remove-password", "set-client-secret"]

        private static func password(_ command: String, _ name: String, _ path: String) -> Command {
            switch command {
            case "set-password": .setPassword(account: name, path: path)
            case "remove-password": .removePassword(account: name, path: path)
            default: .setClientSecret(provider: name, path: path)
            }
        }
    }

    static let usage = """
        usage: photonmail serve --config <path> [--log <path>]
                                                  answer where "listen" in the configuration says; with --log, write to
                                                  this file instead of the terminal, and never more than 2 MiB
               photonmail serve --port <port>     try it on 127.0.0.1 with invented mail; 0 picks a free port
               photonmail serve --socket <path>   try it on a Unix socket, for this user only
               photonmail check [path]            explain a configuration; default photonmail.json
               photonmail create-ledger [path]    make the first send ledger, which sending needs; never replaces one
               photonmail set-password <account> [--config <path>]
                                                  store the password of an account, typed or from standard input
               photonmail remove-password <account> [--config <path>]
               photonmail set-client-secret <provider> [--config <path>]
                                                  store the secret of a provider that people sign in with
               photonmail token                   make a token for an agent, and show it once
               photonmail --version

        Send a token with every request: Authorization: Bearer <token>
        With --port or --socket, serve prints one that works until it stops. With --config, only the
        tokens of its agents work, and none is printed.
        """

    static func main() async {
        // The output may be a pipe, and whoever reads it waits for the address.
        setvbuf(stdout, nil, _IOLBF, 0)
        switch Command(Array(CommandLine.arguments.dropFirst())) {
        case nil:
            fputs(usage + "\n", stderr)
            exit(2)
        case .version:
            print("photonmail \(PhotonMailVersion.current)")
        case .check(let path):
            exit(await CheckCommand.run(path: path))
        case .createLedger(let path):
            exit(await CreateLedgerCommand.run(path: path))
        case .setPassword(let account, let path):
            exit(await PasswordCommands.set(account: account, configuration: path))
        case .removePassword(let account, let path):
            exit(await PasswordCommands.remove(account: account, configuration: path))
        case .setClientSecret(let provider, let path):
            exit(await PasswordCommands.setClientSecret(provider: provider, configuration: path))
        case .token:
            // The only place that has it: no file, no log.
            print(NewToken.text(), terminator: "")
        case .serve(let port):
            await tryOut { .byteStream(try BSDSocketListener(configuration: .init(host: "127.0.0.1", port: port))) }
        case .serveSocket(let path):
            await tryOut {
                try SocketFolder.prepare(for: path)
                return .byteStream(try UnixSocketListener(path: path), name: "unix")
            }
        case .serveConfiguration(let path, let log):
            await exitOnError {
                let output = try log.map { path throws(ServiceLog.Problem) in try ServiceLog(path: path) }
                let say: @Sendable (String) -> Void = { if let output { output.write($0) } else { print($0) } }
                let report: @Sendable (String) -> Void = { if let output { output.write($0) } else { fputs("photonmail: \($0)\n", stderr) } }
                raiseFileLimit()
                do {
                    let configured = try await ConfiguredServer.prepare(
                        path: path, connecting: ConfiguredServer.connecting(with: { PasswordFile(dataFolder: $0) }, report: report))
                    for problem in configured.problems { report(problem) }
                    try await serve(configured, report: report, say: say)
                } catch {
                    guard let output else { throw error }
                    output.write("stopped: \(error)")
                    exit(1)
                }
            }
        }
    }

    /// 1024 connections and the mail servers need more open files than the 256 that macOS gives a program.
    static func raiseFileLimit(to wanted: rlim_t = 4096) {
        var limit = rlimit()
        #if canImport(Glibc)
        let kind = __rlimit_resource_t(RLIMIT_NOFILE.rawValue)
        #else
        let kind = RLIMIT_NOFILE
        #endif
        guard getrlimit(kind, &limit) == 0, limit.rlim_cur < wanted else { return }
        limit.rlim_cur = min(wanted, limit.rlim_max)
        // If it can't be raised, PhotonMail runs with the old one.
        setrlimit(kind, &limit)
    }

    /// Serves what a configuration says, and uses its changes.
    ///
    /// - Parameters:
    ///   - report: told what happens meanwhile.
    ///   - say: shows one line.
    static func serve(
        _ configured: ConfiguredServer, report: @escaping @Sendable (String) -> Void, say: @escaping @Sendable (String) -> Void = { print($0) }
    ) async throws {
        do {
            try await serve(
                configured.mail, names: configured.listening.names, on: try configured.makeListener(),
                announcement: configured.announcement, ending: configured.addressEnding, around: { try await configured.configured.run($0) }, say: say
            ) {
                await withTaskGroup(of: Void.self) { group in
                    group.addTask { await configured.watchCertificate(clock: ContinuousClock(), report: report) }
                    group.addTask { await configured.watchConfiguration(clock: ContinuousClock(), report: report) }
                }
            }
        } catch {
            throw configured.explained(error)
        }
    }

    /// With invented mail and a token for this run.
    private static func tryOut(on makeListener: @escaping @Sendable () throws -> ServerListener) async {
        await exitOnError {
            let (mail, token) = try PhotonMail.trial()
            // The only place that shows a token. It is in no file, and useless after this run.
            try await serve(mail, on: try makeListener(), announcement: "token for this run: \(token.reveal())")
        }
    }

    private static func exitOnError(_ body: @Sendable () async throws -> Void) async {
        do { try await body() }
        catch {
            fputs("photonmail: \(error)\n", stderr)
            exit(1)
        }
    }

    /// Serves PhotonMail, and nothing else, until SIGINT or SIGTERM.
    ///
    /// - Parameters:
    ///   - names: the only ones accepted in `Host`, if there are any.
    ///   - announcement: printed once the server listens.
    ///   - ending: printed after each address.
    ///   - around: runs the server, its argument, with what must go on until after it has stopped.
    ///   - say: shows one line.
    ///   - meanwhile: runs beside the server and is cancelled when that has ended.
    static func serve(
        _ mail: PhotonMail, names: [String] = [], on listener: ServerListener, announcement: String, ending: String = "",
        around: @escaping @Sendable (_ serve: () async throws -> Void) async throws -> Void = { try await $0() },
        say: @escaping @Sendable (String) -> Void = { print($0) },
        meanwhile: @escaping @Sendable () async -> Void = {}
    ) async throws {
        let server = Server(listeners: [listener], protocols: [HTTP1()]) {
            ListedNames(names)
            mail
            NotFoundHandler()
        }
        let signals = try StopSignals()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                defer { signals.stop() }
                try await withThrowingTaskGroup(of: Void.self) { beside in
                    beside.addTask { await meanwhile() }
                    defer { beside.cancelAll() }
                    try await around { try await server.run() }
                }
            }
            group.addTask { if await signals.wait() != nil { server.requestShutdown() } }
            group.addTask {
                // If the server can't start, `run` throws the reason.
                guard let addresses = try? await server.waitUntilRunning() else { return }
                say(announcement)
                for address in addresses { say("listening on \(address)\(ending)") }
            }
            try await group.waitForAll()
        }
    }
}
