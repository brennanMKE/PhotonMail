#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The value of `errno` after a failed call.
struct SystemError: Error {
    let code: Int32
}

/// The calls that change something on the disk. Tests replace them to act out a full disk.
protocol FileCalls: Sendable {
    /// Returns how many bytes were written, which may be fewer than given.
    func write(_ bytes: ArraySlice<UInt8>, to file: Int32) throws(SystemError) -> Int
    func truncate(_ file: Int32, to size: Int64) throws(SystemError)
    func rename(_ name: String, to newName: String, in folder: Int32) throws(SystemError)
    /// Forces the file, and its name in the folder, onto the disk.
    func forceToDisk(_ file: Int32, in folder: Int32) throws(SystemError)
}

struct SystemFileCalls: FileCalls {
    func write(_ bytes: ArraySlice<UInt8>, to file: Int32) throws(SystemError) -> Int {
        let count = bytes.withUnsafeBytes { buffer in retrying { sysWrite(file, buffer.baseAddress, buffer.count) } }
        guard count >= 0 else { throw SystemError(code: errno) }
        return count
    }

    func truncate(_ file: Int32, to size: Int64) throws(SystemError) {
        try check(retrying { Int(ftruncate(file, off_t(size))) })
    }

    func rename(_ name: String, to newName: String, in folder: Int32) throws(SystemError) {
        try check(Int(renameat(folder, name, folder, newName)))
    }

    func forceToDisk(_ file: Int32, in folder: Int32) throws(SystemError) {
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

/// An open file or folder, closed when it goes out of use.
struct Descriptor: ~Copyable {
    let raw: Int32

    deinit { _ = close(raw) }
}
