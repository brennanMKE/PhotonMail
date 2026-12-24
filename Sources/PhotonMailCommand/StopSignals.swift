import HTTPCore
import Synchronization

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The end of the pipe that the signal handler writes to, or -1.
private let signalPipe = Atomic<Int32>(-1)

/// Turns signals into something a task can wait for, without a dispatch queue.
///
/// A signal handler may do very little, but it may write to a pipe. Only one may exist at a time.
struct StopSignals: Sendable {
    struct SystemError: Error, CustomStringConvertible {
        let code: Int32
        var description: String { String(cString: strerror(code)) }
    }

    private let numbers: [Int32]
    private let readEnd: Int32

    init(_ numbers: [Int32] = [SIGINT, SIGTERM]) throws(SystemError) {
        self.numbers = numbers
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { throw SystemError(code: errno) }
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        readEnd = ends[0]
        // Before the handlers are set, so they never see it change.
        signalPipe.store(ends[1], ordering: .sequentiallyConsistent)
        for number in numbers {
            signal(number) { number in
                let saved = errno
                var byte = UInt8(truncatingIfNeeded: number)
                _ = write(signalPipe.load(ordering: .sequentiallyConsistent), &byte, 1)
                errno = saved
            }
        }
    }

    /// Waits for a signal and returns its number, or `nil` after ``stop()``. Call it once. From then
    /// on, another signal ends the process at once.
    ///
    /// - Parameter prepare: called before that, if there was a signal.
    func wait(prepare: @Sendable () -> Void = {}) async -> Int32? {
        // A pool of its own, because this blocks a thread for as long as the server runs.
        let number = await blocking(on: BlockingPool(threads: 1)) { [readEnd] in
            var byte: UInt8 = 0
            var count = read(readEnd, &byte, 1)
            while count < 0, errno == EINTR { count = read(readEnd, &byte, 1) }
            return count == 1 ? Int32(byte) : nil
        }
        if number != nil { prepare() }
        restoreHandlers()
        close(readEnd)
        return number
    }

    /// Ends ``wait()``.
    func stop() {
        restoreHandlers()
        let end = signalPipe.exchange(-1, ordering: .sequentiallyConsistent)
        if end >= 0 { close(end) }
    }

    private func restoreHandlers() {
        for number in numbers { signal(number, SIG_DFL) }
    }
}
