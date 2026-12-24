#if canImport(Darwin)
package import Darwin
#elseif canImport(Glibc)
package import Glibc
#elseif canImport(Musl)
package import Musl
#endif

/// The value of `errno` after a failed call.
package struct SystemError: Error, Sendable, Hashable {
    package let code: Int32

    package init(code: Int32) { self.code = code }
}

/// The calls that change something on the disk. Tests replace them to act out a full disk.
///
/// The send ledger in `Outbox` uses them too, and the checks of folders and files below.
package protocol FileCalls: Sendable {
    /// Returns how many bytes were written, which may be fewer than given.
    func write(_ bytes: ArraySlice<UInt8>, to file: Int32) throws(SystemError) -> Int
    func truncate(_ file: Int32, to size: Int64) throws(SystemError)
    func rename(_ name: String, to newName: String, in folder: Int32) throws(SystemError)
    /// Forces the file, and its name in the folder, onto the disk.
    func forceToDisk(_ file: Int32, in folder: Int32) throws(SystemError)
}

package struct SystemFileCalls: FileCalls {
    package init() {}

    package func write(_ bytes: ArraySlice<UInt8>, to file: Int32) throws(SystemError) -> Int {
        let count = bytes.withUnsafeBytes { buffer in retrying { sysWrite(file, buffer.baseAddress, buffer.count) } }
        guard count >= 0 else { throw SystemError(code: errno) }
        return count
    }

    package func truncate(_ file: Int32, to size: Int64) throws(SystemError) {
        try check(retrying { Int(ftruncate(file, off_t(size))) })
    }

    package func rename(_ name: String, to newName: String, in folder: Int32) throws(SystemError) {
        try check(Int(renameat(folder, name, folder, newName)))
    }

    package func forceToDisk(_ file: Int32, in folder: Int32) throws(SystemError) {
        // The folder first: on macOS only the full sync below makes the drive empty its own cache.
        try check(retrying { Int(fsync(folder)) })
        #if canImport(Darwin)
        if retrying({ Int(fcntl(file, F_FULLFSYNC)) }) >= 0 { return }
        // Not every file system has it.
        guard errno == ENOTSUP || errno == EINVAL || errno == ENOTTY else { throw SystemError(code: errno) }
        #endif
        try check(retrying { Int(fsync(file)) })
    }

    private func check(_ result: Int) throws(SystemError) {
        guard result >= 0 else { throw SystemError(code: errno) }
    }

    private func retrying(_ call: () -> Int) -> Int {
        while true {
            let result = call()
            if result >= 0 || errno != EINTR { return result }
        }
    }
}

private func sysWrite(_ file: Int32, _ bytes: UnsafeRawPointer?, _ count: Int) -> Int {
    write(file, bytes, count)
}

/// Why a folder isn't used.
package enum PrivateFolderError: Error, Sendable, Hashable {
    /// It is a link, isn't a folder, belongs to somebody else, or others may do too much in it.
    case notPrivate
    case cannotOpen(code: Int32)
    case cannotInspect(code: Int32)
}

/// An open file or folder, closed when it goes out of use.
package struct Descriptor: ~Copyable {
    package let raw: Int32

    package init(raw: Int32) { self.raw = raw }

    /// Opens a folder of this user in which others don't have any of the `forbidden` rights.
    package init(privateFolder path: String, forbidden: mode_t) throws(PrivateFolderError) {
        raw = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard raw >= 0 else {
            // A link gives one or the other.
            let code = errno
            throw code == ELOOP || code == ENOTDIR ? .notPrivate : .cannotOpen(code: code)
        }
        let status: stat
        do { status = try self.status() } catch { throw .cannotInspect(code: error.code) }
        guard status.st_uid == geteuid(), status.st_mode & forbidden == 0 else { throw .notPrivate }
    }

    deinit { _ = close(raw) }

    package borrowing func status() throws(SystemError) -> stat {
        var status = stat()
        guard fstat(raw, &status) == 0 else { throw SystemError(code: errno) }
        return status
    }

    /// The file with this name in the folder, without following a link. `nil` if there is none.
    package borrowing func status(of name: String) throws(SystemError) -> stat? {
        var status = stat()
        if fstatat(raw, name, &status, AT_SYMLINK_NOFOLLOW) == 0 { return status }
        guard errno == ENOENT else { throw SystemError(code: errno) }
        return nil
    }
}

extension stat {
    /// An ordinary file of this user that others can't open, with no second name.
    package var isPrivateFile: Bool {
        st_mode & S_IFMT == S_IFREG && st_uid == geteuid() && st_mode & 0o077 == 0 && st_nlink <= 1
    }

    package func isSameFile(as other: stat) -> Bool { st_dev == other.st_dev && st_ino == other.st_ino }
}
