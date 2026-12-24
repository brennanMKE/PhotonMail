import AuditLog

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Opens folders for a command that runs as root, one step at a time from `/`.
///
/// Root may write everywhere, so nobody else may choose where a path leads. Every folder on the way has to belong
/// to root, only root may write there, and no link is followed. Then nobody else can have put anything on the
/// path, and nothing on it can be exchanged.
package enum CheckedPath {
    package struct Problem: Error, Sendable, Hashable, CustomStringConvertible {
        package enum Reason: Sendable, Hashable {
            case isLink
            case notAFolder
            case otherOwner
            case writableByOthers
            case system(code: Int32)
        }

        /// Up to the step that is wrong.
        package let path: String
        package let reason: Reason

        package var description: String {
            let words = switch reason {
            case .isLink:
                "is a symbolic link, and a command that runs as root follows none; write the path without it. On macOS, /etc and /var are links "
                    + "to /private/etc and /private/var"
            case .notAFolder: "isn't a folder"
            case .otherOwner: "must belong to root, or somebody else decides what this command changes as root"
            case .writableByOthers: "can be changed by others than root; try chmod go-w, and chmod -N on macOS"
            case .system(let code): "can't be opened: \(String(cString: strerror(code)))"
            }
            return "\(ShownText.quoted(path)) \(words)"
        }
    }

    /// Opens the folder at `path`, which must be absolute. Blocks.
    ///
    /// - Parameter isLastChecked: whether the last folder has to be root's too. If not, its caller must check it.
    static func open(_ path: String, isLastChecked: Bool, calls: some PasswordFileCalls) throws(Problem) -> Descriptor {
        precondition(path.utf8.first == 0x2F && !path.utf8.contains(0))
        var steps = path.split(separator: "/").filter { $0 != "." }[...]
        var place = "/"
        var folder = Descriptor(raw: systemOpen("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC))
        guard folder.raw >= 0 else { throw Problem(path: place, reason: .system(code: errno)) }
        if !steps.isEmpty || isLastChecked { try check(folder, place, calls) }
        while let step = steps.popFirst() {
            place += (place == "/" ? "" : "/") + step
            let raw = openat(folder.raw, String(step), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard raw >= 0 else {
                // A link gives ELOOP or ENOTDIR.
                let code = errno
                let status = try? folder.status(of: String(step))
                throw Problem(path: place, reason: status.map { $0.st_mode & S_IFMT == S_IFLNK } == true ? .isLink
                    : code == ENOTDIR ? .notAFolder : .system(code: code))
            }
            folder = Descriptor(raw: raw)
            if !steps.isEmpty || isLastChecked { try check(folder, place, calls) }
        }
        return folder
    }

    private static func check(_ folder: borrowing Descriptor, _ place: String, _ calls: some PasswordFileCalls) throws(Problem) {
        let status: stat
        do { status = try folder.status() } catch { throw Problem(path: place, reason: .system(code: error.code)) }
        guard calls.owner(of: status) == 0 else { throw Problem(path: place, reason: .otherOwner) }
        guard status.st_mode & 0o022 == 0, !AccessList.opens(folder.raw) else { throw Problem(path: place, reason: .writableByOthers) }
    }
}

private func systemOpen(_ path: String, _ flags: Int32) -> Int32 { open(path, flags) }
