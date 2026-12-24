import AgentInterface
package import AuditLog
import HTTPCore
package import MailTransport

#if canImport(Darwin)
package import Darwin
#elseif canImport(Glibc)
package import Glibc
#elseif canImport(Musl)
package import Musl
#endif

/// What the file of passwords needs from the system. Tests replace it to act out a full disk, and users that they
/// can't be.
package protocol PasswordFileCalls: FileCalls {
    /// Who runs this program.
    var user: uid_t { get }
    /// Who ran `sudo`, if this program was started with it.
    var sudoUser: uid_t? { get }
    func owner(of status: stat) -> uid_t
    func changeOwner(of file: Int32, to user: uid_t, group: gid_t) throws(SystemError)
}

extension SystemFileCalls: PasswordFileCalls {
    package var user: uid_t { geteuid() }
    /// `sudo` always sets this itself, whatever its caller had there.
    package var sudoUser: uid_t? { getenv("SUDO_UID").flatMap { uid_t(String(cString: $0)) } }
    package func owner(of status: stat) -> uid_t { status.st_uid }
    package func changeOwner(of file: Int32, to user: uid_t, group: gid_t) throws(SystemError) {
        guard fchown(file, user, group) == 0 else { throw SystemError(code: errno) }
    }
}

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
    /// Becomes ``name`` once it is complete. What a crash leaves of it is removed by the next change.
    static let newName = "passwords.new"

    package enum Problem: Error, Sendable, Hashable, CustomStringConvertible {
        package enum Step: Sendable, Hashable { case open, inspect, lock, remove, create, changeOwner, write, forceToDisk, rename }

        case folder(DataFolder.Problem)
        /// Only for root.
        case path(CheckedPath.Problem)
        /// The folder belongs to whoever ran `sudo`.
        case ownFolder
        /// It belongs to another user than a moment ago.
        case folderChanged
        case isLink
        case notAFile
        case otherOwner
        case openToOthers
        case tooLarge
        case damaged
        case inUse
        /// The password can't be one.
        case unusable
        case system(Step, code: Int32)
        /// The new file is in place, but may not be on the disk.
        case uncertain(code: Int32)

        package var description: String {
            switch self {
            case .folder(let problem): "its folder can't be used: \(problem)"
            case .path(let problem): problem.description
            case .ownFolder:
                "its folder belongs to you, so every program that you run could read the passwords. PhotonMail should have a user of its own. "
                    + "If it really runs as you, use this command without sudo"
            case .folderChanged: "its folder was changed meanwhile"
            case .isLink: "it is a symbolic link; remove it"
            case .notAFile: "it isn't an ordinary file"
            case .otherOwner: "it must belong to the same user as its folder"
            case .openToOthers: "other users have access to it, or it has a second name; try chmod 600, and chmod -N on macOS"
            case .tooLarge: "it is larger than \(ConfigurationFile.sizeLimit) bytes"
            case .damaged: "it is damaged. Remove it, and store the passwords again"
            case .inUse: "another command is changing it; try again"
            case .unusable: "the password is empty, longer than \(Credentials.limit) bytes, or has a line break or a zero byte in it"
            case .system(let step, let code): "\(String(cString: strerror(code))) (\(step))"
            case .uncertain(let code): "it was changed, but may not be on the disk yet: \(String(cString: strerror(code))). Do it again"
            }
        }

        /// For a connection. The details are in `photonmail check`.
        var forConnection: PasswordProblem {
            switch self {
            case .folder, .path, .ownFolder, .folderChanged, .isLink, .notAFile, .otherOwner, .openToOthers: .notPrivate
            case .tooLarge, .damaged: .damaged
            case .inUse, .unusable, .system, .uncertain: .unavailable
            }
        }
    }

    private let folder: String
    private let calls: any PasswordFileCalls
    /// A command that runs as root changes the file of another user.
    private let isForRoot: Bool

    /// For the user that PhotonMail runs as.
    package init(dataFolder: String) { self.init(dataFolder: dataFolder, calls: SystemFileCalls(), isForRoot: false) }

    init(dataFolder: String, calls: any PasswordFileCalls, isForRoot: Bool) {
        (folder, self.calls, self.isForRoot) = (dataFolder, calls, isForRoot)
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
    func owner() throws(Problem) -> uid_t { try owner(of: try openFolder()) }

    /// - Parameter edit: returns whether it changed anything.
    private func change(owner: uid_t, _ edit: (inout [StoredPassword]) -> Bool) throws(Problem) -> Bool {
        let folder = try openFolder()
        guard try self.owner(of: folder) == owner else { throw .folderChanged }
        // Never waits. Nothing else locks this folder.
        guard flock(folder.raw, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            throw code == EWOULDBLOCK ? .inUse : .system(.lock, code: code)
        }
        // Part of a new file that a crash left. It may have passwords in it.
        try removeNew(in: folder)
        var all = try read(in: folder, owner: owner)
        guard edit(&all) else { return false }
        let bytes = Self.text(all)
        guard bytes.count <= ConfigurationFile.sizeLimit else { throw .tooLarge }
        do throws(Problem) {
            try writeNew(bytes, in: folder, owner: owner)
        } catch {
            if case .uncertain = error { throw error }
            try? removeNew(in: folder)
            throw error
        }
        return true
    }

    private func removeNew(in folder: borrowing Descriptor) throws(Problem) {
        if unlinkat(folder.raw, Self.newName, 0) != 0, errno != ENOENT { throw .system(.remove, code: errno) }
    }

    private func writeNew(_ bytes: [UInt8], in folder: borrowing Descriptor, owner: uid_t) throws(Problem) {
        let raw = openat(folder.raw, Self.newName, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard raw >= 0 else { throw .system(.create, code: errno) }
        let file = Descriptor(raw: raw)
        // All of this is done to the open file, and before there is anything secret in it.
        if isForRoot {
            let group = try status(of: folder).st_gid
            try step(.changeOwner) { () throws(SystemError) in try calls.changeOwner(of: file.raw, to: owner, group: group) }
        }
        // The umask may have taken away too much.
        guard fchmod(file.raw, 0o600) == 0 else { throw .system(.create, code: errno) }
        try check(file, owner: owner)

        var count = 0
        while count < bytes.count {
            let more = try step(.write) { () throws(SystemError) in try calls.write(bytes[count...], to: file.raw) }
            guard more > 0 else { throw .system(.write, code: EIO) }
            count += more
        }
        try step(.forceToDisk) { () throws(SystemError) in try calls.forceToDisk(file.raw, in: folder.raw) }
        try step(.rename) { () throws(SystemError) in try calls.rename(Self.newName, to: Self.name, in: folder.raw) }
        do throws(SystemError) { try calls.forceToDisk(file.raw, in: folder.raw) } catch { throw .uncertain(code: error.code) }
    }

    // MARK: Reading

    private func read() throws(Problem) -> [StoredPassword] {
        let folder = try openFolder()
        return try read(in: folder, owner: try owner(of: folder))
    }

    /// Empty if there is no file.
    private func read(in folder: borrowing Descriptor, owner: uid_t) throws(Problem) -> [StoredPassword] {
        // Without waiting, or opening a named pipe would hang.
        let raw = openat(folder.raw, Self.name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard raw >= 0 else {
            let code = errno
            switch code {
            case ENOENT: return []
            case ELOOP: throw .isLink
            default: throw .system(.open, code: code)
            }
        }
        let file = Descriptor(raw: raw)
        try check(file, owner: owner)
        let bytes: [UInt8]
        do throws(ConfigurationFile.Problem) { bytes = try ConfigurationFile.contents(of: file.raw) } catch {
            if case .cannotRead(let code) = error { throw .system(.open, code: code) }
            throw .tooLarge
        }
        guard let all = Self.passwords(in: bytes) else { throw .damaged }
        return all
    }

    private func check(_ file: borrowing Descriptor, owner: uid_t) throws(Problem) {
        let status = try status(of: file)
        guard status.st_mode & S_IFMT == S_IFREG else { throw .notAFile }
        guard calls.owner(of: status) == owner else { throw .otherOwner }
        // None at all if the file was replaced since it was opened.
        guard status.st_mode & 0o077 == 0, status.st_nlink <= 1, !AccessList.opens(file.raw) else { throw .openToOthers }
    }

    private func status(of file: borrowing Descriptor) throws(Problem) -> stat {
        do { return try file.status() } catch { throw .system(.inspect, code: error.code) }
    }

    private func step<T>(_ step: Problem.Step, _ body: () throws(SystemError) -> T) throws(Problem) -> T {
        do { return try body() } catch { throw .system(step, code: error.code) }
    }

    // MARK: The folder

    private func openFolder() throws(Problem) -> Descriptor {
        guard isForRoot else {
            do { return try DataFolder.open(folder) } catch { throw .folder(error) }
        }
        let opened: Descriptor
        do { opened = try CheckedPath.open(folder, isLastChecked: false, calls: calls) } catch { throw .path(error) }
        // Whoever it belongs to is PhotonMail's user.
        do { try DataFolder.check(opened) { _ in true } } catch { throw .folder(error) }
        return opened
    }

    private func owner(of folder: borrowing Descriptor) throws(Problem) -> uid_t {
        let owner = calls.owner(of: try status(of: folder))
        guard !isForRoot || owner == 0 || owner != calls.sudoUser else { throw .ownFolder }
        return owner
    }

    // MARK: The text

    /// One JSON object in one line. docs/PASSWORDS.md describes it.
    private static func text(_ all: [StoredPassword]) -> [UInt8] {
        let accounts = all.map { stored in
            [
                "account": .string(stored.account), "user": .string(stored.user), "imap": .string(stored.imap), "smtp": .string(stored.smtp),
                "password": .string(stored.password),
            ] as JSONOutput
        }
        let bytes = (["version": .integer(1), "accounts": .array(accounts)] as JSONOutput).bytes
        return bytes.withReadableSpan { span in span.indices.map { span[$0] } } + [0x0A]
    }

    /// `nil` if anything at all is wrong. Nobody hears where, because the text there may be a password.
    private static func passwords(in bytes: [UInt8]) -> [StoredPassword]? {
        guard let (value, repeated) = ByteBuffer(bytes: bytes).withReadableSpan({ try? JSONReader.read($0) }), repeated.isEmpty,
              let file = members(of: value, ["version", "accounts"]), file["version"]?.content == .integer(1),
              case .array(let entries) = file["accounts"]?.content
        else { return nil }
        var all: [StoredPassword] = []
        var names: Set<[UInt8]> = []
        for entry in entries {
            guard let members = members(of: entry, ["account", "user", "imap", "smtp", "password"]) else { return nil }
            var texts: [String: String] = [:]
            for (key, value) in members {
                guard case .string(let text) = value.content else { return nil }
                texts[key] = String(decoding: text, as: UTF8.self)
            }
            guard let account = texts["account"], let user = texts["user"], let imap = texts["imap"], let smtp = texts["smtp"],
                  let password = texts["password"], names.insert(Array(account.utf8)).inserted
            else { return nil }
            all.append(StoredPassword(account: account, user: user, imap: imap, smtp: smtp, password: password))
        }
        return all
    }

    /// The members of an object that has exactly these keys.
    private static func members(of value: JSONValue, _ keys: Set<String>) -> [String: JSONValue]? {
        guard case .object(let members) = value.content else { return nil }
        let found = Dictionary(members.map { (String(decoding: $0.key, as: UTF8.self), $0.value) }) { first, _ in first }
        return members.count == keys.count && Set(found.keys) == keys ? found : nil
    }
}
