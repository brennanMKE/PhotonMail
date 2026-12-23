#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// What the operating system says about this machine and process.
enum System {
    static var description: String {
        var name = utsname()
        uname(&name)
        func text<T>(_ field: T) -> String {
            withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
        return "\(processor), \(cores) cores, \(text(name.sysname)) \(text(name.release))"
    }

    static var cores: Int { Int(sysconf(Int32(_SC_NPROCESSORS_ONLN))) }

    private static var processor: String {
        #if canImport(Darwin)
        var bytes = [UInt8](repeating: 0, count: 128)
        var size = bytes.count
        guard sysctlbyname("machdep.cpu.brand_string", &bytes, &size, nil, 0) == 0 else { return "unknown processor" }
        return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        #else
        return "unknown processor"
        #endif
    }

    /// Running programs, averaged over 1, 5 and 15 minutes.
    static var load: [Double] {
        var values = [0.0, 0, 0]
        getloadavg(&values, 3)
        return values
    }

    /// Processor time this process has used.
    static var processorTime: Duration {
        var usage = rusage()
        #if canImport(Darwin)
        getrusage(RUSAGE_SELF, &usage)
        #else
        getrusage(__rusage_who_t(RUSAGE_SELF.rawValue), &usage)
        #endif
        func duration(_ time: timeval) -> Duration { .seconds(Int64(time.tv_sec)) + .microseconds(Int64(time.tv_usec)) }
        return duration(usage.ru_utime) + duration(usage.ru_stime)
    }

    /// Threads of this process now, or `nil` where that isn't known.
    static var threadCount: Int? {
        #if canImport(Darwin)
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        guard proc_pidinfo(getpid(), PROC_PIDTASKINFO, 0, &info, size) == size else { return nil }
        return Int(info.pti_threadnum)
        #else
        return nil
        #endif
    }
}
