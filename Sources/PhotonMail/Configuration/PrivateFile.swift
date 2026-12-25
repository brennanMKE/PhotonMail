import AgentInterface
package import AuditLog
import HTTPCore
import MailTransport

#if canImport(Darwin)
package import Darwin
#elseif canImport(Glibc)
package import Glibc
#elseif canImport(Musl)
package import Musl
#endif

/// What a private file needs from the system. Tests replace it to act out a full disk, and users that they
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

/// One small file in the `dataFolder` that only PhotonMail's user can read, such as the passwords.
///
/// - Whatever is wrong with the file or its folder, nothing in it is used.
/// - It is replaced in one step, so there is always the old file or the new one.
/// - No error has anything that is in the file.
///
/// Every call blocks.
package struct PrivateFile: Sendable {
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

    let name: String
    private let folder: String
    private let calls: any PasswordFileCalls
    /// A command that runs as root changes the file of another user.
    private let isForRoot: Bool
    /// Becomes ``name`` once it is complete. What a crash leaves of it is removed by the next change.
    private var newName: String { name + ".new" }

    init(_ name: String, in folder: String, calls: any PasswordFileCalls, isForRoot: Bool) {
        (self.name, self.folder, self.calls, self.isForRoot) = (name, folder, calls, isForRoot)
    }

    /// The user that PhotonMail runs as: the owner of the folder, if that is fine.
    func owner() throws(Problem) -> uid_t { try owner(of: try openFolder()) }

    /// What is in the file, or `nil` if there is none.
    func read() throws(Problem) -> [UInt8]? {
        let folder = try openFolder()
        return try read(in: folder, owner: try owner(of: folder))
    }

    /// 2 seconds. A change takes milliseconds, and `serve` and the commands change files in the same folder.
    static let patience = 40

    /// Replaces the file. Returns `false` if there was nothing to change.
    ///
    /// - Parameters:
    ///   - owner: what ``owner()`` said before, or `nil` if nobody asked.
    ///   - patience: see ``patience``. How often to try again if another program is changing a file in the folder, every 50 ms.
    ///   - edit: gets what is in the file, or `nil` if there is none. Returns what belongs there, or `nil` to leave it.
    func change(owner: uid_t? = nil, patience: Int = Self.patience, _ edit: ([UInt8]?) throws(Problem) -> [UInt8]?) throws(Problem) -> Bool {
        var folder = try openFolder()
        let found = try self.owner(of: folder)
        guard owner == nil || owner == found else { throw .folderChanged }
        // Nothing else locks this folder.
        var tries = 0
        while let code = folder.lock() {
            guard code == EWOULDBLOCK else { throw .system(.lock, code: code) }
            guard tries < patience else { throw .inUse }
            tries += 1
            usleep(50_000)
        }
        // Part of a new file that a crash left. It may have secrets in it.
        try removeNew(in: folder)
        guard let bytes = try edit(try read(in: folder, owner: found)) else { return false }
        guard bytes.count <= ConfigurationFile.sizeLimit else { throw .tooLarge }
        do throws(Problem) {
            try writeNew(bytes, in: folder, owner: found)
        } catch {
            if case .uncertain = error { throw error }
            try? removeNew(in: folder)
            throw error
        }
        return true
    }

    private func removeNew(in folder: borrowing Descriptor) throws(Problem) {
        if unlinkat(folder.raw, newName, 0) != 0, errno != ENOENT { throw .system(.remove, code: errno) }
    }

    private func writeNew(_ bytes: [UInt8], in folder: borrowing Descriptor, owner: uid_t) throws(Problem) {
        let raw = openat(folder.raw, newName, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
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
        try step(.rename) { () throws(SystemError) in try calls.rename(newName, to: name, in: folder.raw) }
        do throws(SystemError) { try calls.forceToDisk(file.raw, in: folder.raw) } catch { throw .uncertain(code: error.code) }
    }

    private func read(in folder: borrowing Descriptor, owner: uid_t) throws(Problem) -> [UInt8]? {
        // Without waiting, or opening a named pipe would hang.
        let raw = openat(folder.raw, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard raw >= 0 else {
            let code = errno
            switch code {
            case ENOENT: return nil
            case ELOOP: throw .isLink
            default: throw .system(.open, code: code)
            }
        }
        let file = Descriptor(raw: raw)
        try check(file, owner: owner)
        do throws(ConfigurationFile.Problem) { return try ConfigurationFile.contents(of: file.raw) } catch {
            if case .cannotRead(let code) = error { throw .system(.open, code: code) }
            throw .tooLarge
        }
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

    /// The members of an object that has exactly these keys.
    static func members(of value: JSONValue, _ keys: Set<String>) -> [String: JSONValue]? {
        guard case .object(let members) = value.content else { return nil }
        let found = Dictionary(members.map { (String(decoding: $0.key, as: UTF8.self), $0.value) }) { first, _ in first }
        return members.count == keys.count && Set(found.keys) == keys ? found : nil
    }

    /// The members of an object that has exactly these keys, all with text.
    static func texts(of value: JSONValue, _ keys: Set<String>) -> [String: String]? {
        guard let members = members(of: value, keys) else { return nil }
        var texts: [String: String] = [:]
        for (key, value) in members {
            guard case .string(let text) = value.content else { return nil }
            texts[key] = String(decoding: text, as: UTF8.self)
        }
        return texts
    }

    /// The members of the whole file, which is one object with exactly these keys and `version` 1. `nil` if anything
    /// is wrong. Nobody hears where, because the text there may be a secret.
    static func file(_ bytes: [UInt8], _ keys: Set<String>) -> [String: JSONValue]? {
        guard let (value, repeated) = ByteBuffer(bytes: bytes).withReadableSpan({ try? JSONReader.read($0) }), repeated.isEmpty,
              let file = members(of: value, keys.union(["version"])), file["version"]?.content == .integer(1)
        else { return nil }
        return file
    }

    /// One line of JSON.
    static func line(_ json: JSONOutput) -> [UInt8] { json.bytes.withReadableSpan { span in span.indices.map { span[$0] } } + [0x0A] }
}
