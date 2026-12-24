import PhotonMail
import Synchronization

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The file of `photonmail serve --log`: what a service has to say when nobody watches. Only its user can read it.
///
/// It is replaced when it is full, and one old file is kept, so both together never have more than twice the limit.
/// Standard output and standard error lead to it as well, for what the system writes when the program crashes.
final class ServiceLog: Sendable {
    enum Problem: Error, CustomStringConvertible {
        case notAPath
        case folder(String, DataFolder.Problem)
        case system(String, code: Int32)
        case notPrivate(String)

        var description: String {
            switch self {
            case .notAPath: "--log needs the path of a file"
            case .folder(let folder, let problem): "the folder of the log, \(CheckReport.shown(folder)): \(problem)"
            case .system(let path, let code): "the log \(CheckReport.shown(path)): \(String(cString: strerror(code)))"
            case .notPrivate(let path):
                "the log \(CheckReport.shown(path)) must be an ordinary file that belongs to the user that runs PhotonMail, and to nobody else; "
                    + "remove it, or try chmod 600"
            }
        }
    }

    /// Of one file, in bytes.
    static let limit = 1024 * 1024

    private let path: String
    private let limit: Int
    /// Whether standard output and standard error lead to the file.
    private let takesOutput: Bool
    private let file: Mutex<Int32>

    /// - Parameter path: in a folder that is as private as the `dataFolder`.
    init(path: String, limit: Int = ServiceLog.limit, takesOutput: Bool = true) throws(Problem) {
        guard let slash = path.lastIndex(of: "/"), path.last != "/", !path.utf8.contains(0) else { throw .notAPath }
        let folder = slash == path.startIndex ? "/" : String(path[..<slash])
        // Then nobody else can put anything at the path.
        do throws(DataFolder.Problem) { try DataFolder.inspect(folder) } catch { throw .folder(folder, error) }
        (self.path, self.limit, self.takesOutput) = (path, limit, takesOutput)
        let first = try Self.open(path)
        file = Mutex(first)
        if takesOutput { Self.takeOutput(first) }
    }
    deinit { file.withLock { _ = close($0) } }

    /// Adds a line with the date. If the disk is full, the line is lost: nobody could be told.
    func write(_ text: String) {
        var now = time(nil)
        var parts = tm()
        gmtime_r(&now, &parts)
        var date = [CChar](repeating: 0, count: 32)
        let count = strftime(&date, date.count, "%Y-%m-%dT%H:%M:%SZ ", &parts)
        // One line may not be larger than the file.
        let line = date.prefix(count).map { UInt8(bitPattern: $0) } + text.utf8.prefix(limit / 2) + [0x0A]
        file.withLock { file in
            var status = stat()
            if fstat(file, &status) != 0 || Int(status.st_size) + line.count > limit { replace(&file) }
            var rest = line[...]
            while !rest.isEmpty {
                let count = rest.withUnsafeBytes { systemWrite(file, $0.baseAddress, $0.count) }
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return }
                rest = rest.dropFirst(count)
            }
        }
    }

    private func replace(_ file: inout Int32) {
        guard rename(path, path + ".1") == 0, let new = try? Self.open(path) else {
            // Better to lose the old lines than to go over the limit.
            ftruncate(file, 0)
            return
        }
        close(file)
        file = new
        if takesOutput { Self.takeOutput(new) }
    }

    private static func takeOutput(_ file: Int32) {
        fflush(stdout)
        dup2(file, STDOUT_FILENO)
        dup2(file, STDERR_FILENO)
    }

    private static func open(_ path: String) throws(Problem) -> Int32 {
        // Without waiting, or opening a named pipe would hang.
        let file = systemOpen(path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard file >= 0 else {
            let code = errno
            throw code == ELOOP ? .notPrivate(path) : .system(path, code: code)
        }
        var status = stat()
        guard fstat(file, &status) == 0, status.st_mode & S_IFMT == S_IFREG, status.st_uid == geteuid(), status.st_mode & 0o077 == 0,
            status.st_nlink == 1
        else {
            close(file)
            throw .notPrivate(path)
        }
        return file
    }
}

private func systemOpen(_ path: String, _ flags: Int32, _ mode: mode_t) -> Int32 { open(path, flags, mode) }
private func systemWrite(_ file: Int32, _ bytes: UnsafeRawPointer?, _ count: Int) -> Int { write(file, bytes, count) }
