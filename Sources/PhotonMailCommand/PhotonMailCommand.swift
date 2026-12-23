import PhotonMail

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The `photonmail` command.
@main
struct PhotonMailCommand {
    static func main() {
        let result = respond(to: Array(CommandLine.arguments.dropFirst()))
        print(result.text)
        exit(result.status)
    }

    /// The text to print and the exit status for `arguments`.
    static func respond(to arguments: [String]) -> (text: String, status: Int32) {
        if arguments == ["--version"] { return ("photonmail \(PhotonMailVersion.current)", 0) }
        return ("usage: photonmail --version", 2)
    }
}
