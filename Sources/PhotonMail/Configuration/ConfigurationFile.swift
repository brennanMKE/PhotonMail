import AgentInterface
import AuditLog
import HTTPCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Reads the file with the configuration and the files that it names, if nobody else could have
/// written them.
package enum ConfigurationFile {
    /// Largest file in bytes.
    package static let sizeLimit = JSONReader.Limits().size

    package enum Problem: Error, Sendable, Hashable, CustomStringConvertible {
        case cannotOpenFolder(code: Int32)
        case cannotOpen(code: Int32)
        case cannotRead(code: Int32)
        case isLink
        case notAFile
        case otherOwner
        case writableByOthers
        case readableByOthers
        case folderOfOtherOwner
        case folderWritableByOthers
        case tooLarge(limit: Int)

        package var description: String {
            switch self {
            case .cannotOpenFolder(let code): "can't open its folder: \(String(cString: strerror(code)))"
            case .cannotOpen(let code): "can't open it: \(String(cString: strerror(code)))"
            case .cannotRead(let code): "can't read it: \(String(cString: strerror(code)))"
            case .isLink: "this is a symbolic link; give the path of the file itself"
            case .notAFile: "this isn't an ordinary file"
            case .otherOwner: "the file must belong to the user that runs PhotonMail, or to root"
            case .writableByOthers: "other users may write to the file; try chmod go-w, and chmod -N on macOS"
            case .readableByOthers: "other users may read the file, but it is secret; try chmod 600, and chmod -N on macOS"
            case .folderOfOtherOwner: "its folder must belong to the user that runs PhotonMail, or to root"
            case .folderWritableByOthers:
                "other users may write to its folder, so they could replace the file; try chmod go-w, and chmod -N on macOS"
            case .tooLarge(let limit): "the file is larger than \(limit) bytes"
            }
        }
    }

    /// Reads and checks the configuration at `path`.
    package static func check(path: String) async throws(Problem) -> ConfigurationCheck {
        check(try await read(path))
    }

    /// The bytes of the file. See ``load(_:isSecret:)`` for what is checked.
    package static func read(_ path: String) async throws(Problem) -> [UInt8] {
        try await blocking { () throws(Problem) in try load(path) }
    }

    /// - Parameter isServing: see ``MailConfiguration/check(_:isServing:)``.
    package static func check(_ bytes: [UInt8], isServing: Bool = false) -> ConfigurationCheck {
        ByteBuffer(bytes: bytes).withReadableSpan { MailConfiguration.check($0, isServing: isServing) }
    }

    /// The bytes of the file. It blocks.
    ///
    /// Everything is checked on what is open, so it can't be exchanged in between. Only the folder
    /// that holds the file is checked, not those above it.
    ///
    /// The file and its folder may belong to this user or to root. Root can write everywhere anyway, and if both are
    /// root's, PhotonMail can't change its own configuration.
    ///
    /// - Parameter isSecret: Nobody else may read the file either, not even its group.
    package static func load(_ path: String, isSecret: Bool = false) throws(Problem) -> [UInt8] {
        try load(path, isSecret: isSecret, calls: SystemFileCalls())
    }

    static func load(_ path: String, isSecret: Bool = false, calls: some PasswordFileCalls) throws(Problem) -> [UInt8] {
        guard let (folder, name) = parts(of: path) else { throw .notAFile }
        let folderFile = open(folder, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard folderFile >= 0 else { throw .cannotOpenFolder(code: errno) }
        defer { close(folderFile) }
        let folderStatus = try status(of: folderFile)
        guard [calls.user, 0].contains(calls.owner(of: folderStatus)) else { throw .folderOfOtherOwner }
        guard folderStatus.st_mode & 0o022 == 0, !AccessList.opens(folderFile) else { throw .folderWritableByOthers }

        return try load(name, in: folderFile, isSecret: isSecret) { [calls.user, 0].contains(calls.owner(of: $0)) }
    }

    /// The folder and the name of the file. `nil` if the path can't be one of a file.
    static func parts(of path: String) -> (folder: String, name: String)? {
        var folder = "."
        var name = path[...]
        if let slash = path.utf8.lastIndex(of: 0x2F) {
            folder = slash == path.startIndex ? "/" : String(path[..<slash])
            name = path[path.utf8.index(after: slash)...]
        }
        // C would stop at the zero byte and open another file.
        return name.isEmpty || path.utf8.contains(0) ? nil : (folder, String(name))
    }

    /// The same for a file in an open folder, which the caller has checked.
    static func load(_ name: String, in folder: Int32, isSecret: Bool = false, hasRightOwner: (stat) -> Bool) throws(Problem) -> [UInt8] {
        // Without waiting, or opening a named pipe would hang.
        let file = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else {
            let code = errno
            throw code == ELOOP ? .isLink : .cannotOpen(code: code)
        }
        defer { close(file) }
        let fileStatus = try status(of: file)
        guard fileStatus.st_mode & S_IFMT == S_IFREG else { throw .notAFile }
        guard hasRightOwner(fileStatus) else { throw .otherOwner }
        guard !isSecret || (fileStatus.st_mode & 0o077 == 0 && !AccessList.opens(file)) else { throw .readableByOthers }
        guard fileStatus.st_mode & 0o022 == 0, !AccessList.opens(file) else { throw .writableByOthers }
        return try contents(of: file)
    }

    private static func status(of file: Int32) throws(Problem) -> stat {
        var status = stat()
        guard fstat(file, &status) == 0 else { throw .cannotRead(code: errno) }
        return status
    }

    /// Reads to the end, because the size may change after it was asked for.
    static func contents(of file: Int32) throws(Problem) -> [UInt8] {
        var bytes: [UInt8] = []
        var piece = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = systemRead(file, &piece, piece.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw .cannotRead(code: errno) }
            if count == 0 { return bytes }
            bytes += piece.prefix(count)
            guard bytes.count <= sizeLimit else { throw .tooLarge(limit: sizeLimit) }
        }
    }
}

private func systemRead(_ file: Int32, _ bytes: UnsafeMutableRawPointer, _ count: Int) -> Int { read(file, bytes, count) }
