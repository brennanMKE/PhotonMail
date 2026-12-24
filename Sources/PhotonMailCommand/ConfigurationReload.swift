import HTTPCore
import PhotonMail

extension ConfiguredServer {
    /// How often ``watchConfiguration(clock:report:)`` looks at the file. A token that leaked works at most
    /// this much longer, so it is short.
    static let reloadInterval = Duration.seconds(5)

    /// Looks at the configuration again and again, and uses its tokens and roles if it has changed. `report` is
    /// told once what that did.
    ///
    /// If the file has a mistake or can't be read safely, nothing changes, because what it means isn't certain.
    /// If it is right but can't be used without a restart, the tokens that it takes away are revoked all the same.
    ///
    /// The whole file is read each time, because its size and time may stay the same when it changes. That is
    /// at most 1 MiB, and nothing else happens if the bytes are the same.
    func watchConfiguration<C: Clock>(clock: C, report: @Sendable (String) -> Void) async where C.Duration == Duration {
        var seen = contents
        var reported: ConfigurationFile.Problem?
        while (try? await clock.sleep(for: Self.reloadInterval)) != nil {
            do throws(ConfigurationFile.Problem) {
                let new = try await ConfigurationFile.read(path)
                reported = nil
                guard new != seen else { continue }
                seen = new
                report(use(new))
            } catch {
                if error != reported { report(unused("\(error)")) }
                reported = error
            }
        }
    }

    /// Returns what to tell the owner.
    private func use(_ contents: [UInt8]) -> String {
        let check = ConfigurationFile.check(contents, isServing: true)
        guard let configuration = check.configuration else { return unused("\n" + CheckReport(check).text) }
        do {
            return "the changed configuration is in use: \(try configured.apply(configuration))"
        } catch {
            return "the changed configuration \(CheckReport.shown(path)) can't be used as a whole: \(error)"
        }
    }

    private func unused(_ reason: String) -> String {
        "nothing in the configuration \(CheckReport.shown(path)) was applied, so tokens that it revokes still work: \(reason)"
    }
}
