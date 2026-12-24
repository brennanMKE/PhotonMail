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

/// What `photonmail serve --config` serves. If one exists, everything about it was checked, and no
/// socket was opened for that.
struct ConfiguredServer: Sendable {
    enum Refusal: Error, CustomStringConvertible {
        case file(path: String, ConfigurationFile.Problem)
        /// What `photonmail check` says about the file.
        case configuration(path: String, report: String)
        case nowhereToListen(path: String)
        case certificate(CertificateFiles.Problem)
        case dataFolder(path: String, DataFolder.Problem)
        case portInUse(address: String, port: UInt16)
        /// `ConfigurationReader` refuses such a file, so this is a mistake in PhotonMail.
        case unsafe

        var description: String {
            switch self {
            case .file(let path, let problem): "\(CheckReport.shown(path)): \(problem)"
            case .configuration(let path, let report): "can't use \(CheckReport.shown(path))\n\(report)"
            case .nowhereToListen(let path):
                "\(CheckReport.shown(path)) has no \"listen\", which says where to answer; see docs/CONFIGURATION.md"
            case .certificate(let problem): problem.description
            case .dataFolder(let path, let problem): "\"dataFolder\", \(CheckReport.shown(path)): \(problem)"
            case .portInUse(let address, let port):
                "port \(port) at \(address) is in use. If PhotonMail was just stopped, the system may keep the port for about "
                    + "30 seconds: start it again then. Otherwise another program has it"
            case .unsafe: "refusing to answer other machines without TLS, a name and a token"
            }
        }
    }

    private struct TLS: Sendable {
        let files: CertificateFiles
        let first: CertificateFiles.Loaded
        let store: TLSIdentityStore
    }

    /// Of the configuration.
    let path: String
    /// What the file had when it was checked.
    let contents: [UInt8]
    let configured: ConfiguredMail
    var mail: PhotonMail { configured.mail }
    let listening: MailConfiguration.Listening
    private let tls: TLS?

    static func prepare(path: String) async throws(Refusal) -> ConfiguredServer {
        let contents: [UInt8]
        do throws(ConfigurationFile.Problem) { contents = try await ConfigurationFile.read(path) }
        catch { throw .file(path: path, error) }
        let check = ConfigurationFile.check(contents)
        guard let configuration = check.configuration else {
            throw .configuration(path: path, report: CheckReport(check).text)
        }
        guard let listening = configuration.listening else { throw .nowhereToListen(path: path) }
        // The reader checked this. Once more, because it matters most.
        guard listening.isLoopback
            || (listening.tls != nil && !listening.names.isEmpty && configuration.agents.contains { !$0.tokens.isEmpty })
        else { throw .unsafe }

        if let folder = configuration.dataFolder {
            do throws(DataFolder.Problem) { try await DataFolder.check(folder) } catch { throw .dataFolder(path: folder, error) }
        }

        var tls: TLS?
        if let paths = listening.tls {
            let files = CertificateFiles(paths, besides: path, names: listening.names)
            do throws(CertificateFiles.Problem) {
                let first = try await files.load()
                tls = TLS(files: files, first: first, store: TLSIdentityStore(first.identity))
            } catch {
                throw .certificate(error)
            }
        }
        guard let configured = try? ConfiguredMail(configuration) else { throw .unsafe }
        return ConfiguredServer(path: path, contents: contents, configured: configured, listening: listening, tls: tls)
    }

    /// Nothing listens before the server runs.
    func makeListener() throws -> ServerListener {
        let (host, port) = (listening.address, listening.port)
        // Agents send their tokens here. With reuse, macOS lets this start on a port that another program
        // has at a wider or narrower address, and that program could get them. The cost is that the port
        // can stay taken for about 30 seconds after a stop.
        let tcp = TCPConfiguration(allowLocalEndpointReuse: false)
        guard let store = tls?.store else {
            guard listening.isLoopback else { throw Refusal.unsafe }
            return .byteStream(try BSDSocketListener(configuration: .init(host: host, port: port, tcp: tcp)))
        }
        return .byteStream(name: "https") { bind in
            let configuration = TLSConfiguration(identityStore: store, alpn: bind.alpnTokens)
            #if canImport(Network)
            return try TCPListener(configuration: .init(host: host, port: port, tcp: tcp), tls: configuration)
            #else
            return try TLSSocketListener(configuration: .init(host: host, port: port, tcp: tcp), tls: configuration)
            #endif
        }
    }

    /// Says what a failure to listen means.
    func explained(_ error: any Error) -> any Error {
        if case TransportError.failed(code: EADDRINUSE) = error {
            Refusal.portInUse(address: listening.address, port: listening.port)
        } else {
            error
        }
    }

    var announcement: String {
        let mailbox = "no mailbox is connected yet: agents can sign in, but every mail command is refused"
        return tls.map { "certificate valid until \($0.first.notAfter)\n\(mailbox)" } ?? mailbox
    }

    var addressEnding: String { tls == nil ? "" : " with HTTPS" }

    /// Uses renewed certificates until it is cancelled.
    func watchCertificate<C: Clock>(clock: C, report: @Sendable (String) -> Void) async where C.Duration == Duration {
        guard let tls else { return }
        await tls.files.watch(for: tls.store, inUse: tls.first, clock: clock, report: report)
    }
}
