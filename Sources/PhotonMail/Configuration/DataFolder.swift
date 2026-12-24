import AuditLog
import HTTPCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The folder for PhotonMail's own files. This only looks at it: nothing here makes or changes anything,
/// least of all a ledger, because a new one has the whole budget.
package enum DataFolder {
    package enum Problem: Error, Sendable, Hashable, CustomStringConvertible {
        case missing
        case cannotOpen(code: Int32)
        case cannotInspect(code: Int32)
        case isLink
        case notAFolder
        case otherOwner
        case openToOthers
        case notWritable

        package var description: String {
            switch self {
            case .missing: "there is no such folder; make it as the user that runs PhotonMail, with mkdir -m 700"
            case .cannotOpen(let code): "can't open it: \(String(cString: strerror(code)))"
            case .cannotInspect(let code): "can't look at it: \(String(cString: strerror(code)))"
            case .isLink: "this is a symbolic link; give the path of the folder itself"
            case .notAFolder: "this isn't a folder"
            case .otherOwner: "the folder must belong to the user that runs PhotonMail"
            case .openToOthers: "other users have access to the folder; try chmod 700, and chmod -N on macOS"
            case .notWritable: "PhotonMail can't use its own folder; try chmod 700"
            }
        }
    }

    /// Throws unless the folder belongs to this user and nobody else has any access, also not through an
    /// access control list. The folders above it aren't checked.
    package static func check(_ path: String) async throws(Problem) {
        try await blocking { () throws(Problem) in try inspect(path) }
    }

    /// It blocks.
    package static func inspect(_ path: String) throws(Problem) {
        // Without waiting, or opening a named pipe would hang.
        let file = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else {
            let code = errno
            throw switch code {
            case ENOENT: .missing
            case ELOOP: .isLink
            default: .cannotOpen(code: code)
            }
        }
        defer { close(file) }
        // Of what is open, so it can't be exchanged in between.
        var status = stat()
        guard fstat(file, &status) == 0 else { throw .cannotInspect(code: errno) }
        guard status.st_mode & S_IFMT == S_IFDIR else { throw .notAFolder }
        guard status.st_uid == geteuid() else { throw .otherOwner }
        guard status.st_mode & 0o077 == 0, !AccessList.opens(file) else { throw .openToOthers }
        guard status.st_mode & 0o700 == 0o700 else { throw .notWritable }
    }
}
