import AgentInterface
import AuditLog
import HTTPCore
package import MailTransport

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The password of one account, and what it may be used for. Printing it, also inside something else, doesn't show it.
struct StoredPassword: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let account: String
    let user: String
    /// The names of the servers that may get it.
    let imap: String
    let smtp: String
    let password: String

    var description: String { "StoredPassword(hidden)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }

    /// Compares bytes, because `==` takes some different texts as equal.
    func isNamed(_ name: String) -> Bool { account.utf8.elementsEqual(name.utf8) }

    /// Whether the password was stored for the servers and the user name that the account has now.
    func isFor(_ account: MailConfiguration.Account) -> Bool {
        isNamed(account.name.description) && user.utf8.elementsEqual(account.user.utf8) && imap.utf8.elementsEqual(account.imap.name.utf8)
            && smtp.utf8.elementsEqual(account.smtp.name.utf8)
    }
}

/// Whether an account has a password that can be used.
package enum PasswordState: Sendable, Hashable {
    case stored
    case missing
    /// For other servers or another user name than the configuration has now.
    case storedForOther
}

/// The passwords of the accounts: the file `passwords` in the `dataFolder`, which only PhotonMail's user can read.
///
/// - It is read again for each connection, so a change needs no restart.
/// - Whatever is wrong with the file or its folder, no password in it is used.
/// - It is replaced in one step, so there is always the old file or the new one.
/// - No error has anything that is in the file.
package struct PasswordFile: PasswordSource {
    static let name = "passwords"
    package typealias Problem = PrivateFile.Problem

    private let file: PrivateFile

    /// For the user that PhotonMail runs as.
    package init(dataFolder: String) { self.init(dataFolder: dataFolder, calls: SystemFileCalls(), isForRoot: false) }

    init(dataFolder: String, calls: any PasswordFileCalls, isForRoot: Bool) {
        file = PrivateFile(Self.name, in: dataFolder, calls: calls, isForRoot: isForRoot)
    }

    // MARK: Using it

    package func password(for account: MailConfiguration.Account) async throws(PasswordProblem) -> String {
        let all: [StoredPassword]
        do throws(Problem) { all = try await blocking { () throws(Problem) in try read() } } catch { throw error.forConnection }
        guard let stored = all.first(where: { $0.isNamed(account.name.description) }) else { throw .missing }
        guard stored.isFor(account) else { throw .storedForOther }
        return stored.password
    }

    /// One for each account, in the same order. If there is no file, all are missing.
    package func states(of accounts: [MailConfiguration.Account]) async throws(Problem) -> [PasswordState] {
        try await blocking { () throws(Problem) in
            let all = try read()
            return accounts.map { account in
                guard let stored = all.first(where: { $0.isNamed(account.name.description) }) else { return .missing }
                return stored.isFor(account) ? .stored : .storedForOther
            }
        }
    }

    // MARK: Changing it

    /// Stores the password for the servers and the user name that the account has now, in place of an older one.
    ///
    /// - Parameter owner: what ``owner()`` said before.
    func store(_ password: String, for account: MailConfiguration.Account, owner: uid_t) throws(Problem) {
        // What couldn't be used for a login isn't stored either.
        guard (try? Credentials(user: account.user, password: password)) != nil else { throw .unusable }
        let new = StoredPassword(
            account: account.name.description, user: account.user, imap: account.imap.name, smtp: account.smtp.name, password: password)
        _ = try change(owner: owner) { all in
            all.removeAll { $0.isNamed(new.account) }
            all.append(new)
            return true
        }
    }

    /// Returns `false` if there was none. The account needn't be in the configuration any more.
    func remove(_ account: String, owner: uid_t) throws(Problem) -> Bool {
        try change(owner: owner) { all in
            let count = all.count
            all.removeAll { $0.isNamed(account) }
            return all.count < count
        }
    }

    /// The user that PhotonMail runs as: the owner of the folder, if that is fine.
    func owner() throws(Problem) -> uid_t { try file.owner() }

    /// - Parameter edit: returns whether it changed anything.
    private func change(owner: uid_t, _ edit: (inout [StoredPassword]) -> Bool) throws(Problem) -> Bool {
        try file.change(owner: owner) { (bytes) throws(Problem) in
            var all = try Self.passwords(in: bytes)
            return edit(&all) ? Self.text(all) : nil
        }
    }

    private func read() throws(Problem) -> [StoredPassword] { try Self.passwords(in: try file.read()) }

    // MARK: The text

    /// One JSON object in one line. docs/PASSWORDS.md describes it.
    private static func text(_ all: [StoredPassword]) -> [UInt8] {
        let accounts = all.map { stored in
            [
                "account": .string(stored.account), "user": .string(stored.user), "imap": .string(stored.imap), "smtp": .string(stored.smtp),
                "password": .string(stored.password),
            ] as JSONOutput
        }
        return PrivateFile.line(["version": .integer(1), "accounts": .array(accounts)])
    }

    /// Empty if there is no file. Anything wrong in it makes all of it damaged.
    private static func passwords(in bytes: [UInt8]?) throws(Problem) -> [StoredPassword] {
        guard let bytes else { return [] }
        guard case .array(let entries) = PrivateFile.file(bytes, ["accounts"])?["accounts"]?.content else { throw .damaged }
        var all: [StoredPassword] = []
        var names: Set<[UInt8]> = []
        for entry in entries {
            guard let texts = PrivateFile.texts(of: entry, ["account", "user", "imap", "smtp", "password"]),
                  let account = texts["account"], let user = texts["user"], let imap = texts["imap"], let smtp = texts["smtp"],
                  let password = texts["password"], names.insert(Array(account.utf8)).inserted
            else { throw .damaged }
            all.append(StoredPassword(account: account, user: user, imap: imap, smtp: smtp, password: password))
        }
        return all
    }
}
