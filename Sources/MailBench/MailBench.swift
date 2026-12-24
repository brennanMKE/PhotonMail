#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Benchmarks. They print Markdown, for docs/benchmarks/.
@main
struct MailBench {
    static func main() async throws {
        setvbuf(stdout, nil, _IOLBF, 0)
        #if DEBUG
        print("**This is a debug build, so the numbers mean nothing.** Use `swift run -c release MailBench`.\n")
        #endif
        let all = ["parse", "reply", "middleware", "contention", "together"]
        let chosen = CommandLine.arguments.count > 1 ? Array(CommandLine.arguments.dropFirst()) : all
        guard chosen.allSatisfy(all.contains) else {
            print("usage: MailBench [\(all.joined(separator: "] ["))]")
            exit(2)
        }
        print("Machine: \(System.description). Load average before: \(System.load.map { decimal($0) }.joined(separator: ", ")).")
        for name in chosen {
            switch name {
            case "parse": try await ParseBench.run()
            case "reply": try await ReplyBench.run()
            case "middleware": try await ServerBench.middleware()
            case "contention": try await ServerBench.contention()
            default: try await ServerBench.together()
            }
        }
    }
}
