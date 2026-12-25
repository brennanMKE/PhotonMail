import PhotonMail

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// `photonmail create-ledger`: makes the first send ledger. Only the owner may call for it, so nothing else in the
/// program does.
enum CreateLedgerCommand {
    /// Returns the exit status: 0 only if there is a new ledger now.
    static func run(path: String) async -> Int32 {
        func refuse(_ reason: String) -> Int32 {
            Output.complain("photonmail: no ledger was made: \(reason)\n")
            return 1
        }
        let check: ConfigurationCheck
        do throws(ConfigurationFile.Problem) { check = try await ConfigurationFile.check(path: path) }
        catch { return refuse("\(CheckReport.shown(path)): \(error)") }
        guard let configuration = check.configuration else { return refuse("can't use \(CheckReport.shown(path))\n\(CheckReport(check).text)") }
        guard let dataFolder = configuration.dataFolder else { return refuse("\(CheckReport.shown(path)) has no \"dataFolder\"") }
        do throws(DataFolder.Problem) { try await DataFolder.check(dataFolder) }
        catch { return refuse("\"dataFolder\", \(CheckReport.shown(dataFolder)): \(error)") }

        let folder = CheckReport.shown(LedgerSetup.folder(in: dataFolder))
        do throws(LedgerSetup.Problem) { try await LedgerSetup.create(in: dataFolder) }
        catch { return refuse("\(folder): \(error)") }
        Output.say("""
            Made a new send ledger in \(folder).

            It knows of no mail that was sent. So every limit starts at zero, and a message that an agent submits again is
            sent again. For the first ledger that is right. If PhotonMail has sent mail before, look at audit.jsonl in
            \(CheckReport.shown(dataFolder)) before agents go on.

            If photonmail serve is running, start it again.
            """)
        return 0
    }
}
