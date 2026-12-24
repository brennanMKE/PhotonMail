import AuditLog
import HTTPCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Changes the stored passwords, for the commands of the owner.
///
/// They run as PhotonMail's user, or as root with `sudo`. As root, nobody but root may have a say in what is
/// changed: see ``CheckedPath``. The configuration then has to be in a folder that only root can change, because
/// it says where the passwords are and which servers get them. The new file belongs to the owner of the `dataFolder`.
package struct PasswordSetup: Sendable {
    package enum Problem: Error, Sendable, CustomStringConvertible {
        case file(path: String, ConfigurationFile.Problem)
        /// A folder on the way to the configuration. Only for root.
        case path(CheckedPath.Problem)
        /// What `photonmail check` says about the file.
        case configuration(path: String, report: String)
        case noDataFolder(path: String)
        /// The configuration belongs neither to root nor to PhotonMail's user.
        case otherOwner(path: String)
        case unknownAccount([String])
        case noPassword
        case passwords(folder: String, PasswordFile.Problem)

        package var description: String {
            switch self {
            case .file(let path, .cannotOpen(code: EACCES)), .file(let path, .cannotOpenFolder(code: EACCES)):
                "\(ShownText.quoted(path)): you may not read it. Run this command with sudo"
            case .file(let path, let problem): "\(ShownText.quoted(path)): \(problem)"
            case .path(let problem): "the configuration can't be used: \(problem)"
            case .configuration(let path, let report): "can't use \(ShownText.quoted(path))\n\(report)"
            case .noDataFolder(let path): "\(ShownText.quoted(path)) has no \"dataFolder\", where the passwords belong"
            case .otherOwner(let path): "\(ShownText.quoted(path)) must belong to root or to the user that runs PhotonMail"
            // Not the name that was given: it could be a password in the wrong place.
            case .unknownAccount(let names):
                "the configuration has no account with this name. "
                    + (names.isEmpty ? "It has none at all" : "It has \(names.prefix(20).map { ShownText.shortened($0) }.joined(separator: ", "))")
                    + (names.count > 20 ? " and \(names.count - 20) more" : "")
            case .noPassword: "no password is stored for an account with this name"
            case .passwords(let folder, let problem): "the file \(ShownText.quoted(folder + "/" + PasswordFile.name)): \(problem)"
            }
        }
    }

    private let accounts: [MailConfiguration.Account]
    private let folder: String
    private let file: PasswordFile
    private let owner: uid_t

    /// Reads the configuration and checks everything, so that nobody types a password for nothing.
    package static func open(configuration path: String) async throws(Problem) -> PasswordSetup {
        try await open(configuration: path, calls: SystemFileCalls())
    }

    static func open(configuration path: String, calls: some PasswordFileCalls) async throws(Problem) -> PasswordSetup {
        try await blocking { () throws(Problem) in try PasswordSetup(path, calls) }
    }

    private init(_ path: String, _ calls: some PasswordFileCalls) throws(Problem) {
        let isRoot = calls.user == 0
        let (bytes, configurationOwner) = isRoot ? try Self.loadAsRoot(path, calls) : (try Self.load(path, calls), calls.user)
        let check = ConfigurationFile.check(bytes)
        guard let configuration = check.configuration else { throw .configuration(path: path, report: CheckReport(check).text) }
        guard let folder = configuration.dataFolder else { throw .noDataFolder(path: path) }
        accounts = configuration.accounts
        self.folder = folder
        file = PasswordFile(dataFolder: folder, calls: calls, isForRoot: isRoot)
        do throws(PasswordFile.Problem) { owner = try file.owner() } catch { throw .passwords(folder: folder, error) }
        guard !isRoot || configurationOwner == 0 || configurationOwner == owner else { throw .otherOwner(path: path) }
    }

    private static func load(_ path: String, _ calls: some PasswordFileCalls) throws(Problem) -> [UInt8] {
        do throws(ConfigurationFile.Problem) { return try ConfigurationFile.load(path, calls: calls) } catch { throw .file(path: path, error) }
    }

    /// The bytes of the file, and whose it is.
    private static func loadAsRoot(_ path: String, _ calls: some PasswordFileCalls) throws(Problem) -> ([UInt8], uid_t) {
        guard let (folder, name) = ConfigurationFile.parts(of: path) else { throw .file(path: path, .notAFile) }
        // The current folder may be anybody's, so its own path is checked too.
        guard let absolute = folder.hasPrefix("/") ? folder : currentFolder().map({ $0 + "/" + folder })
        else { throw .file(path: path, .cannotOpenFolder(code: errno)) }
        let opened: Descriptor
        do throws(CheckedPath.Problem) { opened = try CheckedPath.open(absolute, isLastChecked: true, calls: calls) } catch { throw .path(error) }
        var owner: uid_t = 0
        do throws(ConfigurationFile.Problem) {
            // Whose it may be depends on what it says, so the caller checks that.
            let bytes = try ConfigurationFile.load(name, in: opened.raw) { status in
                owner = calls.owner(of: status)
                return true
            }
            return (bytes, owner)
        } catch {
            throw .file(path: path, error)
        }
    }

    private static func currentFolder() -> String? {
        guard let path = getcwd(nil, 0) else { return nil }
        defer { free(path) }
        return String(cString: path)
    }

    /// What the owner should see before typing the password: where it will be sent.
    package func destination(of account: String) throws(Problem) -> String {
        let account = try self.account(account)
        return "Account \(ShownText.quoted(account.name.description)): logs in as \(ShownText.quoted(account.user)) at \(account.imap.name) and \(account.smtp.name)."
    }

    package func store(_ password: String, for account: String) async throws(Problem) {
        let account = try self.account(account)
        try await changing { () throws(PasswordFile.Problem) in try file.store(password, for: account, owner: owner) }
    }

    package func remove(_ account: String) async throws(Problem) {
        guard try await changing({ () throws(PasswordFile.Problem) in try file.remove(account, owner: owner) }) else { throw .noPassword }
    }

    private func account(_ name: String) throws(Problem) -> MailConfiguration.Account {
        guard let account = accounts.first(where: { $0.name.description.utf8.elementsEqual(name.utf8) }) else {
            throw .unknownAccount(accounts.map(\.name.description))
        }
        return account
    }

    private func changing<T: Sendable>(_ body: @escaping @Sendable () throws(PasswordFile.Problem) -> T) async throws(Problem) -> T {
        do throws(PasswordFile.Problem) { return try await blocking(body) } catch { throw .passwords(folder: folder, error) }
    }
}
