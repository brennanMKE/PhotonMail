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

        /// Returns `nil` for arguments that aren't a command.
        init?(_ arguments: [String]) {
            switch arguments.count {
            case 1 where arguments == ["--version"]:
                self = .version
            case 3 where arguments[0] == "serve" && arguments[1] == "--port":
                guard let port = UInt16(arguments[2]) else { return nil }
                self = .serve(port: port)
            default:
                return nil
            }
        }
    }

    static let usage = """
        usage: photonmail serve --port <port>   answer on 127.0.0.1 only; 0 picks a free port
               photonmail --version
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
        case .serve(let port):
            do { try await serve(port: port) }
            catch {
                fputs("photonmail: \(error)\n", stderr)
                exit(1)
            }
        }
    }

    /// Serves PhotonMail, and nothing else, until SIGINT or SIGTERM.
    static func serve(port: UInt16) async throws {
        let listener = try BSDSocketListener(configuration: .init(host: "127.0.0.1", port: port))
        let mail = try PhotonMail()
        let server = Server(listeners: [listener], protocols: [HTTP1()]) {
            mail
            NotFoundHandler()
        }
        let signals = try StopSignals()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                defer { signals.stop() }
                try await server.run()
            }
            group.addTask { if await signals.wait() { server.requestShutdown() } }
            group.addTask {
                // If the server can't start, `run` throws the reason.
                guard let addresses = try? await server.waitUntilRunning() else { return }
                for address in addresses { print("listening on \(address)") }
            }
            try await group.waitForAll()
        }
    }
}
