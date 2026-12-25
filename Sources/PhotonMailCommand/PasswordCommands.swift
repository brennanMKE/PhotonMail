import PhotonMail

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// `photonmail set-password` and `photonmail remove-password`. No message has a password in it.
enum PasswordCommands {
    /// Returns the exit status: 0 only if the password is stored now.
    static func set(account: String, configuration path: String, input: Int32 = STDIN_FILENO) async -> Int32 {
        // A core file could have the password in it.
        var none = rlimit()
        #if canImport(Glibc)
        setrlimit(__rlimit_resource_t(RLIMIT_CORE.rawValue), &none)
        #else
        setrlimit(RLIMIT_CORE, &none)
        #endif
        do {
            // Everything that can go wrong before somebody types a password.
            let setup = try await PasswordSetup.open(configuration: path)
            let destination = try setup.destination(of: account)
            Output.complain(destination + "\n")
            let password = try await PasswordInput.read(from: input) { Output.complain($0) }
            try await setup.store(password, for: account)
            Output.say("Stored the password. PhotonMail uses it from the next connection on, and only for these servers and this user name.")
            return 0
        } catch {
            Output.complain("photonmail: no password was stored: \(error)\n")
            return 1
        }
    }

    /// Returns the exit status: 0 only if there was a password and it is gone.
    static func remove(account: String, configuration path: String) async -> Int32 {
        do {
            try await PasswordSetup.open(configuration: path).remove(account)
            Output.say("Removed the password. A connection that is open already goes on until it ends: restart PhotonMail to end it now.")
            return 0
        } catch {
            Output.complain("photonmail: no password was removed: \(error)\n")
            return 1
        }
    }
}
