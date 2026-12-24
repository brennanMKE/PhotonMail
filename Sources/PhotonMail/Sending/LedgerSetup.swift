import HTTPCore
import Outbox

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The send ledger in the `dataFolder` of the configuration.
package enum LedgerSetup {
    /// Why there is no ledger to use. Its text is for the owner, with what to do.
    package struct Problem: Error, Equatable, CustomStringConvertible {
        let reason: LedgerError

        package var description: String { LedgerSetup.words(reason) }
    }

    /// The ledger locks its folder, so it has one of its own.
    package static func folder(in dataFolder: String) -> String { dataFolder + "/ledger" }

    /// Makes the first ledger, and its folder if that is missing. **Only for the command of the owner:** a new ledger
    /// has the whole budget. `scripts/check.sh` fails if anything else calls it.
    ///
    /// Throws if there is a ledger, also a damaged one. Never changes or removes one.
    package static func create(in dataFolder: String) async throws(Problem) {
        let folder = folder(in: dataFolder)
        do throws(LedgerError) {
            try await blocking { () throws(LedgerError) in
                // One that exists is checked by the ledger.
                if mkdir(folder, 0o700) != 0, errno != EEXIST { throw .system(.create, code: errno) }
            }
            try await SendLedger.create(folder: folder)
        } catch {
            throw Problem(reason: error)
        }
    }

    /// Why the ledger can't be used now, or `nil`. For a program that sends nothing. It lets go of the ledger again.
    package static func problem(in dataFolder: String) async -> Problem? {
        do throws(LedgerError) {
            _ = try await SendLedger(folder: folder(in: dataFolder)).recall()
            return nil
        } catch {
            return Problem(reason: error)
        }
    }

    private static func words(_ problem: LedgerError) -> String {
        let again = "Then start PhotonMail again"
        return switch problem {
        case .missing, .system(.openFolder, code: ENOENT):
            "it is missing. If PhotonMail never sent mail, make the first one with photonmail create-ledger, and start PhotonMail again. "
                + "Otherwise somebody has removed it: look at docs/SEND-LEDGER.md first"
        case .alreadyExists: "there is one already. It is never replaced, because a new one would forget what was sent"
        case .damaged: "it is damaged, and stays as it is. See docs/SEND-LEDGER.md"
        case .inUse: "another PhotonMail has it. Wait until that has ended. \(again)"
        case .notPrivate: "its folder and file must belong to the user that runs PhotonMail, and others must have no access: try chmod 700 for the "
            + "folder and chmod 600 for the file, and chmod -N for both on macOS. \(again)"
        case .olderCopy, .replaced: "it was replaced or changed while it was in use. See docs/SEND-LEDGER.md"
        case .notAccepted: "it isn't ready"
        case .system(let step, let code): "\(String(cString: strerror(code))) (\(step)). \(again)"
        }
    }
}
