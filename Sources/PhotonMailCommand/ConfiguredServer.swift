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
        case noTLS
        case dataFolder(path: String, DataFolder.Problem)
        case accounts(path: String, ConfiguredMail.StartProblem)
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
            case .noTLS: TLSSupport.missing
            case .dataFolder(let path, let problem): "\"dataFolder\", \(CheckReport.shown(path)): \(problem)"
            case .accounts(let path, let problem): "can't use \(CheckReport.shown(path)): \(problem)"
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
    /// What doesn't work, although the server can start. For the owner.
    let problems: [String]

    /// Makes the accounts of a configuration ready to be connected.
    typealias Connecting = (MailConfiguration) async throws(ConfiguredMail.StartProblem) -> ConfiguredMail

    /// Connects accounts to their real servers.
    ///
    /// - Parameters:
    ///   - passwords: makes the source of them for a `dataFolder`.
    ///   - report: told later what goes wrong with an account.
    static func connecting(
        with passwords: @escaping @Sendable (_ dataFolder: String) -> any PasswordSource, report: @escaping @Sendable (String) -> Void
    ) -> Connecting {
        { (configuration) async throws(ConfiguredMail.StartProblem) in
            // Without accounts there is nothing to write down either, unless people sign in.
            if configuration.accounts.isEmpty, configuration.signIn == nil, let empty = try? ConfiguredMail(configuration) { return empty }
            guard let folder = configuration.dataFolder else { throw .noDataFolder }
            return try await ConfiguredMail.connected(
                configuration, passwords: passwords(folder), now: { Int64(time(nil)) }, report: report, isNamed: CertificateFiles.isCertificate(_:for:))
        }
    }

    /// - Parameter connecting: without it, no account is connected.
    static func prepare(
        path: String, connecting: Connecting? = nil, hasTLS: Bool = TLSSupport.isAvailable
    ) async throws(Refusal) -> ConfiguredServer {
        let contents: [UInt8]
        do throws(ConfigurationFile.Problem) { contents = try await ConfigurationFile.read(path) }
        catch { throw .file(path: path, error) }
        let check = ConfigurationFile.check(contents)
        guard let configuration = check.configuration else {
            throw .configuration(path: path, report: CheckReport(check).text)
        }
        guard let listening = configuration.listening else { throw .nowhereToListen(path: path) }
        // Before the certificate is read, because the errors about it would be misleading.
        guard hasTLS || listening.tls == nil else { throw .noTLS }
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
        // Last, because it takes the ledger.
        let configured: ConfiguredMail
        var ledgerProblem: LedgerSetup.Problem?
        if let connecting {
            do throws(ConfiguredMail.StartProblem) { configured = try await connecting(configuration) }
            catch { throw .accounts(path: path, error) }
            ledgerProblem = configured.ledgerProblem
        } else {
            guard let unconnected = try? ConfiguredMail(configuration) else { throw .unsafe }
            configured = unconnected
            // Nothing is sent, but the owner should know now.
            if let folder = configuration.dataFolder, configuration.accounts.contains(where: { $0.limit != nil }) {
                ledgerProblem = await LedgerSetup.problem(in: folder)
            }
        }
        var problems: [String] = []
        if let ledgerProblem {
            problems.append(
                "no mail can be sent, because of the send ledger in \(CheckReport.shown(LedgerSetup.folder(in: configuration.dataFolder ?? ""))): "
                    + "\(ledgerProblem)")
        }
        if configured.isConnected { problems += await passwordProblems(configuration) }
        if configured.peopleAddress != nil { problems += await clientSecretProblems(configuration) }
        return ConfiguredServer(
            path: path, contents: contents, configured: configured, listening: listening, tls: tls, problems: problems)
    }

    /// A provider without a secret may be right, but not one with a secret that was stored for something else.
    private static func clientSecretProblems(_ configuration: MailConfiguration) async -> [String] {
        guard let folder = configuration.dataFolder, let providers = configuration.signIn?.providers,
              let states = try? await SignInFile(dataFolder: folder).states(of: providers)
        else { return [] }
        return zip(providers, states).filter { $0.1 == .storedForOther }.map { provider, _ in
            "the client secret of the provider \(CheckReport.shown(provider.name)) is for another issuer or client, so it isn't used. If the "
                + "configuration is right, store it again with photonmail set-client-secret"
        }
    }

    /// What the owner should know about the passwords at the start. The server starts all the same, because they can be
    /// stored while it runs.
    private static func passwordProblems(_ configuration: MailConfiguration) async -> [String] {
        guard let folder = configuration.dataFolder else { return [] }
        let states: [PasswordState]
        do throws(PasswordFile.Problem) { states = try await PasswordFile(dataFolder: folder).states(of: configuration.accounts) } catch {
            return ["no account can be connected, because of the file \(CheckReport.shown(folder + "/passwords")): \(error)"]
        }
        func names(_ state: PasswordState) -> String? {
            let names = zip(configuration.accounts, states).filter { $0.1 == state }.map { CheckReport.shown($0.0.name.description) }
            guard !names.isEmpty else { return nil }
            return "the account\(names.count == 1 ? "" : "s") \(names.prefix(20).joined(separator: ", "))"
                + (names.count > 20 ? " and \(names.count - 20) more" : "")
        }
        return [
            names(.missing).map { "no password is stored for \($0). Store it with photonmail set-password" },
            names(.storedForOther).map {
                "the password of \($0) is for other servers or another user name, so it isn't used. If the configuration is right, "
                    + "store it again with photonmail set-password"
            },
        ].compactMap { $0 }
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
        return TLSSupport.listener(host: host, port: port, tcp: tcp, store: store)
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
        let mailbox = configured.isConnected
            ? "each account is connected when an agent first needs it"
            : "no mailbox is connected: agents can sign in, but every mail command is refused"
        let people = configured.peopleAddress.map { "\npeople sign in at \($0)" } ?? ""
        return (tls.map { "certificate valid until \($0.first.notAfter)\n" } ?? "") + mailbox + people
    }

    var addressEnding: String { tls == nil ? "" : " with HTTPS" }

    /// Uses renewed certificates until it is cancelled.
    func watchCertificate<C: Clock>(clock: C, report: @Sendable (String) -> Void) async where C.Duration == Duration {
        guard let tls else { return }
        await tls.files.watch(for: tls.store, inUse: tls.first, clock: clock, report: report)
    }
}
