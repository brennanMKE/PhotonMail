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
    /// It is a link, isn't a folder, belongs to somebody else, or others may do too much in it, also through an
    /// access control list.
    case notPrivate
    case cannotOpen(code: Int32)
    case cannotInspect(code: Int32)
}

/// An open file or folder, closed when it goes out of use.
package struct Descriptor: ~Copyable {
    package let raw: Int32
    private var isLocked = false

    package init(raw: Int32) { self.raw = raw }

    /// Opens a folder of this user in which others don't have any of the `forbidden` rights, and none at all through
    /// an access control list.
    package init(privateFolder path: String, forbidden: mode_t) throws(PrivateFolderError) {
        raw = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard raw >= 0 else {
            // A link gives one or the other.
            let code = errno
            throw code == ELOOP || code == ENOTDIR ? .notPrivate : .cannotOpen(code: code)
        }
        let status: stat
        do { status = try self.status() } catch { throw .cannotInspect(code: error.code) }
        guard status.st_uid == geteuid(), status.st_mode & forbidden == 0, !AccessList.opens(raw) else { throw .notPrivate }
    }

    deinit {
        // A program that is just being started has a copy, and closing this one alone would leave it locked.
        if isLocked { flock(raw, LOCK_UN) }
        close(raw)
    }

    /// Locks it against other programs until this goes out of use. Never waits, and returns the error if it fails:
    /// `EWOULDBLOCK` if somebody else has the lock.
    package mutating func lock() -> Int32? {
        guard flock(raw, LOCK_EX | LOCK_NB) == 0 else { return errno }
        isLocked = true
        return nil
    }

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

    /// Whether this is an ordinary file of `owner` that others can't open, with no second name.
    ///
    /// - Parameter status: what ``status()`` just said, or the same for its name.
    package borrowing func isPrivateFile(_ status: stat, of owner: uid_t = geteuid()) -> Bool {
        status.st_mode & S_IFMT == S_IFREG && status.st_uid == owner && status.st_mode & 0o077 == 0 && status.st_nlink <= 1
            && !AccessList.opens(raw)
    }
}

/// Access control lists. The mode of a file doesn't show them on macOS. **The only check of them.**
package enum AccessList {
    /// Whether a list may give anybody more than the mode of this open file or folder says. Any entry that allows
    /// something counts, whatever it is and for whom. macOS puts entries that deny on some folders; those are fine.
    /// If the list can't be read, the answer is yes.
    ///
    /// On Linux it is always no, because there the mode shows it: its group bits are the most that a list can give.
    package static func opens(_ file: Int32) -> Bool {
        #if canImport(Darwin)
        guard let list = acl_get_fd_np(file, ACL_TYPE_EXTENDED) else {
            // There is none, or the file system has none.
            return errno != ENOENT && errno != ENOTSUP && errno != EOPNOTSUPP
        }
        defer { acl_free(UnsafeMutableRawPointer(list)) }
        var entry: acl_entry_t?
        var which = ACL_FIRST_ENTRY.rawValue
        while acl_get_entry(list, which, &entry) == 0, let found = entry {
            var tag = ACL_UNDEFINED_TAG
            guard acl_get_tag_type(found, &tag) == 0, tag == ACL_EXTENDED_DENY else { return true }
            which = ACL_NEXT_ENTRY.rawValue
        }
        #endif
        return false
    }
}

extension stat {
    package func isSameFile(as other: stat) -> Bool { st_dev == other.st_dev && st_ino == other.st_ino }
}
