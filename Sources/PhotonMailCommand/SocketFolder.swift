import PhotonMail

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
        case notPrivate(folder: String, DataFolder.Problem)

        var description: String {
            switch self {
            case .system(let folder, let code): "\(CheckReport.shown(folder)): \(String(cString: strerror(code)))"
            case .notPrivate(let folder, let problem): "the folder of the socket, \(CheckReport.shown(folder)): \(problem)"
            }
        }
    }

    /// Creates the folder of `path` if it is missing. One that exists is checked, never changed.
    static func prepare(for path: String) throws(Problem) {
        var folder = "."
        if let slash = path.lastIndex(of: "/") { folder = slash == path.startIndex ? "/" : String(path[..<slash]) }
        if mkdir(folder, 0o700) != 0, errno != EEXIST { throw .system(folder: folder, code: errno) }
        // The same rules as for the folder of PhotonMail's own files.
        do throws(DataFolder.Problem) { try DataFolder.inspect(folder) } catch { throw .notPrivate(folder: folder, error) }
    }
}
