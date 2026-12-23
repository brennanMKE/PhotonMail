#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The folder of a Unix socket. Nobody else may enter it, so nobody else can reach the socket or
/// put another in its place.
enum SocketFolder {
    enum Problem: Error, CustomStringConvertible {
        case system(folder: String, code: Int32)
        case notPrivate(folder: String)

        var description: String {
            switch self {
            case .system(let folder, let code): "\(folder): \(String(cString: strerror(code)))"
            case .notPrivate(let folder): "\(folder) must be a folder that belongs to you, with mode 0700"
            }
        }
    }

    /// Creates the folder of `path` if it is missing. One that exists is checked, never changed.
    static func prepare(for path: String) throws(Problem) {
        var folder = "."
        if let slash = path.lastIndex(of: "/") { folder = slash == path.startIndex ? "/" : String(path[..<slash]) }
        if mkdir(folder, 0o700) != 0, errno != EEXIST { throw .system(folder: folder, code: errno) }
        var status = stat()
        // lstat, so a link isn't followed.
        guard lstat(folder, &status) == 0 else { throw .system(folder: folder, code: errno) }
        guard status.st_mode & S_IFMT == S_IFDIR, status.st_uid == geteuid(), status.st_mode & 0o077 == 0 else {
            throw .notPrivate(folder: folder)
        }
    }
}
