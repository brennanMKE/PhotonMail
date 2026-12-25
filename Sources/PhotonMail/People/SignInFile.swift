import AgentInterface
import AuditLog
import HTTPCore
import MailCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The secrets for signing in: the file `sign-in` in the `dataFolder`, which only PhotonMail's user can read. It is
/// handled like the file of passwords: see ``PrivateFile``.
///
/// - **The key that signs the cookies.** PhotonMail makes it by itself. A new one signs everybody out and does nothing
///   else, so a missing file is no problem, unlike a missing ledger.
/// - **The client secret of each provider,** if it has one. It is stored for one issuer and one client ID, and never sent
///   to another: whoever changes the configuration doesn't get it.
package struct SignInFile: Sendable {
    static let name = "sign-in"
    static let keyLength = 32
    /// The longest client secret, in bytes.
    static let secretLimit = 1024

    package struct Problem: Error, Sendable, Hashable, CustomStringConvertible {
        let reason: PrivateFile.Problem

        package var description: String {
            switch reason {
            case .damaged: "it is damaged. Remove it, and store the client secrets again with photonmail set-client-secret. Everybody is signed out then"
            case .unusable: "the client secret is empty, longer than \(SignInFile.secretLimit) bytes, or has a character in it that isn't plain ASCII"
            case .ownFolder:
                "its folder belongs to you, so every program that you run could read the secrets. PhotonMail should have a user of its own. "
                    + "If it really runs as you, use this command without sudo"
            default: reason.description
            }
        }
    }

    /// What is in the file. Printing it doesn't show it.
    package struct Secrets: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
        let cookieKey: [UInt8]
        fileprivate(set) var clients: [Client]

        package var description: String { "SignInFile.Secrets(hidden)" }
        package var debugDescription: String { description }
        package var customMirror: Mirror { Mirror(self, children: [:]) }

        /// `nil` if there is none for exactly this issuer and client.
        func secret(for provider: MailConfiguration.SignInSettings.Provider) -> String? {
            clients.first { $0.provider == provider.name && $0.isFor(provider) }?.secret
        }

        func state(of provider: MailConfiguration.SignInSettings.Provider) -> PasswordState {
            guard let client = clients.first(where: { $0.provider == provider.name }) else { return .missing }
            return client.isFor(provider) ? .stored : .storedForOther
        }
    }

    struct Client: Sendable {
        let provider: String
        let issuer: String
        let clientID: String
        let secret: String

        func isFor(_ provider: MailConfiguration.SignInSettings.Provider) -> Bool {
            issuer.utf8.elementsEqual(provider.issuer.utf8) && clientID.utf8.elementsEqual(provider.clientID.utf8)
        }
    }

    private let file: PrivateFile

    /// For the user that PhotonMail runs as.
    package init(dataFolder: String) { self.init(dataFolder: dataFolder, calls: SystemFileCalls(), isForRoot: false) }

    init(dataFolder: String, calls: any PasswordFileCalls, isForRoot: Bool) {
        file = PrivateFile(Self.name, in: dataFolder, calls: calls, isForRoot: isForRoot)
    }

    // MARK: Using it

    /// For the start of the program. Makes the file if there is none.
    package func prepare() async throws(Problem) -> Secrets {
        try await waiting { file throws(PrivateFile.Problem) in
            var secrets = Secrets(cookieKey: [], clients: [])
            _ = try file.change(patience: 40) { bytes throws(PrivateFile.Problem) in
                secrets = try bytes.map(Self.secrets) ?? Self.empty()
                return bytes == nil ? Self.text(secrets) : nil
            }
            return secrets
        }
    }

    /// One for each provider, in the same order. If there is no file, all are missing.
    package func states(of providers: [MailConfiguration.SignInSettings.Provider]) async throws(Problem) -> [PasswordState] {
        try await waiting { file throws(PrivateFile.Problem) in
            guard let secrets = try file.read().map(Self.secrets) else { return providers.map { _ in .missing } }
            return providers.map(secrets.state)
        }
    }

    /// For the owner.
    static func words(for state: PasswordState, provider: String) -> String {
        switch state {
        case .stored: "A client secret is stored for it."
        case .missing:
            "No client secret is stored for it. If the provider gave you one, store it with photonmail set-client-secret \(provider)."
        case .storedForOther:
            "Its client secret was stored for another issuer or client, so it isn't used. If the file is right, store it again with "
                + "photonmail set-client-secret \(provider)."
        }
    }

    // MARK: Changing it

    /// Makes a new key for the cookies, so that no cookie from before works after the next start. A program that runs goes on with
    /// the old one.
    func replaceKey() async throws(Problem) {
        try await waiting { file throws(PrivateFile.Problem) in
            _ = try file.change(patience: 40) { bytes throws(PrivateFile.Problem) in
                guard let bytes else { return nil }
                return Self.text(Secrets(cookieKey: Self.newKey(), clients: try Self.secrets(bytes).clients))
            }
        }
    }

    /// Stores the secret for the issuer and the client that the provider has now, in place of an older one. Blocks.
    ///
    /// - Parameter owner: what ``owner()`` said before.
    func store(_ secret: String, for provider: MailConfiguration.SignInSettings.Provider, owner: uid_t) throws(PrivateFile.Problem) {
        guard (1...Self.secretLimit).contains(secret.utf8.count), secret.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else { throw .unusable }
        _ = try file.change(owner: owner) { bytes throws(PrivateFile.Problem) in
            var secrets = try bytes.map(Self.secrets) ?? Self.empty()
            secrets.clients.removeAll { $0.provider == provider.name }
            secrets.clients.append(Client(provider: provider.name, issuer: provider.issuer, clientID: provider.clientID, secret: secret))
            return Self.text(secrets)
        }
    }

    /// Blocks.
    func owner() throws(PrivateFile.Problem) -> uid_t { try file.owner() }

    private func waiting<T: Sendable>(_ body: @escaping @Sendable (PrivateFile) throws(PrivateFile.Problem) -> T) async throws(Problem) -> T {
        do throws(PrivateFile.Problem) {
            return try await blocking { [file] () throws(PrivateFile.Problem) in try body(file) }
        } catch { throw Problem(reason: error) }
    }

    // MARK: The text

    private static func empty() -> Secrets { Secrets(cookieKey: newKey(), clients: []) }

    /// From the system's secure generator.
    private static func newKey() -> [UInt8] {
        var system = SystemRandomNumberGenerator()
        return (0..<keyLength).map { _ in .random(in: 0 ... .max, using: &system) }
    }

    /// One JSON object in one line. docs/SIGNING-IN.md describes it.
    private static func text(_ secrets: Secrets) -> [UInt8] {
        let clients = secrets.clients.map { client in
            [
                "provider": .string(client.provider), "issuer": .string(client.issuer), "clientID": .string(client.clientID),
                "secret": .string(client.secret),
            ] as JSONOutput
        }
        let key = secrets.cookieKey.map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
        return PrivateFile.line(["version": .integer(1), "cookieKey": .string(key), "clients": .array(clients)])
    }

    /// Anything unexpected makes all of it damaged.
    private static func secrets(_ bytes: [UInt8]) throws(PrivateFile.Problem) -> Secrets {
        guard let members = PrivateFile.file(bytes, ["cookieKey", "clients"]), case .string(let digits) = members["cookieKey"]?.content,
              let words = SHA256.words(hex: digits), case .array(let entries) = members["clients"]?.content
        else { throw .damaged }
        var clients: [Client] = []
        for entry in entries {
            guard let texts = PrivateFile.texts(of: entry, ["provider", "issuer", "clientID", "secret"]), let provider = texts["provider"],
                  let issuer = texts["issuer"], let clientID = texts["clientID"], let secret = texts["secret"],
                  !clients.contains(where: { $0.provider == provider })
            else { throw .damaged }
            clients.append(Client(provider: provider, issuer: issuer, clientID: clientID, secret: secret))
        }
        let key = words.indices.flatMap { index in stride(from: 24, through: 0, by: -8).map { UInt8(truncatingIfNeeded: words[index] >> UInt32($0)) } }
        return Secrets(cookieKey: key, clients: clients)
    }
}
