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
        case serveConfiguration(path: String)
        case check(path: String)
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
            case 1 where arguments == ["check"]:
                self = .check(path: CheckCommand.defaultPath)
            case 2 where arguments[0] == "check" && !arguments[1].isEmpty && !arguments[1].hasPrefix("-"):
                self = .check(path: arguments[1])
            case 1 where arguments == ["token"]:
                self = .token
            default:
                return nil
            }
        }
    }

    static let usage = """
        usage: photonmail serve --config <path>   answer where "listen" in the configuration says
               photonmail serve --port <port>     try it on 127.0.0.1 with invented mail; 0 picks a free port
               photonmail serve --socket <path>   try it on a Unix socket, for this user only
               photonmail check [path]            explain a configuration; default photonmail.json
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
        case .serveConfiguration(let path):
            await exitOnError {
                let configured = try await ConfiguredServer.prepare(path: path)
                do {
                    try await serve(
                        configured.mail, names: configured.listening.names, on: try configured.makeListener(),
                        announcement: configured.announcement, ending: configured.addressEnding
                    ) {
                        let report: @Sendable (String) -> Void = { fputs("photonmail: \($0)\n", stderr) }
                        await withTaskGroup(of: Void.self) { group in
                            group.addTask { await configured.watchCertificate(clock: ContinuousClock(), report: report) }
                            group.addTask { await configured.watchConfiguration(clock: ContinuousClock(), report: report) }
                        }
                    }
                } catch {
                    throw configured.explained(error)
                }
            }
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
    ///   - meanwhile: runs beside the server and is cancelled when that has ended.
    static func serve(
        _ mail: PhotonMail, names: [String] = [], on listener: ServerListener, announcement: String, ending: String = "",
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
                    try await server.run()
                }
            }
            group.addTask { if await signals.wait() { server.requestShutdown() } }
            group.addTask {
                // If the server can't start, `run` throws the reason.
                guard let addresses = try? await server.waitUntilRunning() else { return }
                print(announcement)
                for address in addresses { print("listening on \(address)\(ending)") }
            }
            try await group.waitForAll()
        }
    }
}
