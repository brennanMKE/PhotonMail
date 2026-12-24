#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Where the ledger gets its time from. See docs/SEND-LEDGER.md.
struct LedgerClock: Sendable {
    struct Reading: Sendable, Hashable {
        /// Different after each start of the machine.
        var boot: [UInt8]
        /// Milliseconds on a clock that nobody can set and that also runs while the machine sleeps. Only
        /// the difference between two readings with the same `boot` means something.
        var elapsed: Int64
        /// Seconds since 1970. The ledger only shows it. The outbox uses it for a role's limit on the age of
        /// the message replied to, never for how long an approval holds.
        var wall: Int64
    }

    let read: @Sendable () -> Reading

    static let system: LedgerClock = {
        // Without the system's answer, this process counts as a boot of its own. Then no time counts
        // that passed before it, which only makes limits last longer.
        let boot = bootID() ?? RandomID.bytes()
        return LedgerClock {
            #if canImport(Darwin)
            let elapsed = milliseconds(CLOCK_MONOTONIC_RAW)
            #else
            let elapsed = milliseconds(CLOCK_BOOTTIME)
            #endif
            return Reading(boot: boot, elapsed: elapsed, wall: milliseconds(CLOCK_REALTIME) / 1000)
        }
    }()

    private static func milliseconds(_ clock: clockid_t) -> Int64 {
        var time = timespec()
        guard clock_gettime(clock, &time) == 0 else { return 0 }
        return Int64(time.tv_sec) * 1000 + Int64(time.tv_nsec) / 1_000_000
    }

    /// The system's ID for this start of the machine.
    private static func bootID() -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: 64)
        #if canImport(Darwin)
        var size = bytes.count
        guard sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0) == 0 else { return nil }
        #else
        let file = open("/proc/sys/kernel/random/boot_id", O_RDONLY | O_CLOEXEC)
        guard file >= 0 else { return nil }
        defer { _ = close(file) }
        guard systemRead(file, &bytes, bytes.count) > 0 else { return nil }
        #endif
        let id = bytes.prefix { $0 > 0x20 }
        return id.count >= 32 ? Array(id) : nil
    }
}

#if !canImport(Darwin)
private func systemRead(_ file: Int32, _ bytes: UnsafeMutableRawPointer, _ count: Int) -> Int { read(file, bytes, count) }
#endif

enum RandomID {
    /// 16 random bytes.
    static func bytes() -> [UInt8] { (0..<16).map { _ in UInt8.random(in: 0...255) } }
}
