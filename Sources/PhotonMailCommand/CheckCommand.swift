import PhotonMail

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// `photonmail check`: explains a configuration, or says what is wrong with it.
enum CheckCommand {
    /// In the current folder.
    static let defaultPath = "photonmail.json"

    /// Returns the exit status: 0 if PhotonMail can use the file, also with warnings, and 1 if not.
    static func run(path: String) async -> Int32 {
        do {
            let check = try await ConfigurationFile.check(path: path)
            var folderProblem: DataFolder.Problem?
            if let folder = check.configuration?.dataFolder {
                do throws(DataFolder.Problem) { try await DataFolder.check(folder) } catch { folderProblem = error }
            }
            var passwords = CheckReport.Passwords.unknown
            if folderProblem == nil, let configuration = check.configuration, let folder = configuration.dataFolder {
                do throws(PasswordFile.Problem) {
                    passwords = .states(try await PasswordFile(dataFolder: folder).states(of: configuration.accounts))
                } catch {
                    passwords = .problem(error)
                }
            }
            var clientSecrets = CheckReport.ClientSecrets.unknown
            if folderProblem == nil, let folder = check.configuration?.dataFolder, let signIn = check.configuration?.signIn {
                do throws(SignInFile.Problem) {
                    clientSecrets = .states(try await SignInFile(dataFolder: folder).states(of: signIn.providers))
                } catch {
                    clientSecrets = .problem(error)
                }
            }
            let report = CheckReport(check, folderProblem: folderProblem, passwords: passwords, clientSecrets: clientSecrets)
            Output.say(report.text, terminator: "")
            if !TLSSupport.isAvailable, check.configuration?.listening?.tls != nil {
                Output.complain("photonmail: \(TLSSupport.missing)\n")
                return 1
            }
            return report.isUsable ? 0 : 1
        } catch {
            Output.complain("photonmail: \(CheckReport.shown(path)): \(error)\n")
            return 1
        }
    }
}
