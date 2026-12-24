import MailCore
import Policy

/// What `photonmail check` prints. All text from the file is in quotes, with whatever can't be seen
/// written as `\uXXXX`.
package struct CheckReport: Sendable, Equatable {
    /// More problems than this are only counted.
    package static let problemLimit = 50

    package let text: String
    /// The file can be used. Warnings don't change that.
    package let isUsable: Bool

    package init(_ check: ConfigurationCheck) {
        var writer = Writer()
        isUsable = check.configuration != nil
        var warnings = check.count(.warning)
        if let configuration = check.configuration { warnings += writer.explain(configuration) }

        if !check.problems.isEmpty {
            writer.line("Problems in the file")
            // Errors first, in case there are too many to show.
            let sorted = check.problems.filter { $0.severity == .error } + check.problems.filter { $0.severity == .warning }
            for problem in sorted.prefix(Self.problemLimit) { writer.line("  \(problem)") }
            if sorted.count > Self.problemLimit { writer.line("  and \(sorted.count - Self.problemLimit) more") }
            writer.line()
        }
        let counts = "\(Self.count(check.count(.error), "error")), \(Self.count(warnings, "warning"))."
        writer.line(isUsable ? counts : counts + " PhotonMail can't use this file.")
        text = writer.text
    }

    /// `text` in quotes, with whatever can't be seen written as `\uXXXX`.
    package static func shown(_ text: String) -> String { ShownText.quoted(text) }

    private static func count(_ number: Int, _ word: String) -> String { "\(number) \(word)\(number == 1 ? "" : "s")" }

    private struct Writer {
        var text = ""

        mutating func line(_ line: String = "") { text += line + "\n" }

        /// Returns how many warnings it wrote.
        mutating func explain(_ configuration: MailConfiguration) -> Int {
            var warnings = 0
            explain(configuration.listening)
            for account in configuration.accounts {
                line("Account \(quoted(account.name.description))")
                line("  Sends as \(quoted(account.address.description)) and logs in as \(quoted(account.user)).")
                line("  IMAP: \(account.imap.name), port \(account.imap.port). SMTP: \(account.smtp.name), port \(account.smtp.port).")
                line()
            }
            for group in configuration.groups {
                line("Group \(quoted(group.name))")
                let members = group.members.map(RoleExplanation.words).joined(separator: ", ")
                line("  \(members.isEmpty ? "Nobody" : members).")
                line()
            }
            for role in configuration.roles {
                let explanation = RoleExplanation(role)
                line("Role \(quoted(role.name)) for the account \(quoted(role.account.description))")
                if !explanation.can.isEmpty { line("  Can:") }
                for ability in explanation.can { line("    - \(ability.words(true))") }
                if !explanation.cannot.isEmpty { line("  Can't:") }
                for ability in explanation.cannot { line("    - \(ability.words(false))") }
                line("  Limits:")
                for limit in explanation.limits { line("    - \(limit)") }
                for risk in explanation.risks { line("  warning: \(risk.words)") }
                warnings += explanation.risks.count
                line()
            }
            for agent in configuration.agents {
                line("Agent \(quoted(agent.name))")
                for role in agent.roles {
                    line("  Has the role \(quoted(role.name)) for the account \(quoted(role.account.description)).")
                }
                let accounts = Set(agent.roles.map(\.account))
                let others = configuration.accounts.map(\.name).filter { !accounts.contains($0) }
                if !others.isEmpty {
                    line("  Can't use the \(others.count == 1 ? "account" : "accounts") "
                        + others.map { quoted($0.description) }.joined(separator: ", ") + ".")
                }
                let tokens = agent.tokens.map { quoted($0.agent.tokenID) }.joined(separator: ", ")
                line(tokens.isEmpty ? "  Has no token that works, so it can't connect." : "  Can connect with the token \(tokens).")
                if !agent.revokedTokens.isEmpty {
                    line("  Can't connect any more with the token \(agent.revokedTokens.map(quoted).joined(separator: ", ")).")
                }
                if Self.combinesAttachmentsAndSending(agent) {
                    line("  warning: It can open attachments with one role and send mail with another, so it can pass on what is in them.")
                    warnings += 1
                }
                line()
            }
            return warnings
        }

        private mutating func explain(_ listening: MailConfiguration.Listening?) {
            line("Listening")
            defer { line() }
            guard let listening else {
                return line("  The file has no \"listen\", so photonmail serve can't use it yet.")
            }
            let port = listening.port == 0 ? "a free port" : "port \(listening.port)"
            line("  Answers at \(listening.address), \(port), \(listening.tls == nil ? "without TLS" : "with HTTPS").")
            if listening.isLoopback {
                line("  Only programs on this machine can connect.")
            } else if ["0.0.0.0", "::"].contains(listening.address) {
                line("  This means every network that this machine is in, so all machines there can try to connect.")
            } else {
                line("  Other machines can connect.")
            }
            line("  Every request needs the token of an agent.")
            let names = listening.names.map(quoted).joined(separator: ", ")
            line(names.isEmpty
                ? "  Agents have to call it localhost, or use its address."
                : "  Agents have to use \(listening.names.count == 1 ? "the name" : "one of the names") \(names). Requests for any other are refused.")
            if let tls = listening.tls {
                line("  The certificate is in \(quoted(tls.certificate)), and its private key in \(quoted(tls.privateKey)).")
                line("  This check doesn't open them. While it runs, photonmail serve uses new files within a minute.")
            }
        }

        /// Across roles. Each role warns about itself.
        private static func combinesAttachmentsAndSending(_ agent: MailConfiguration.Agent) -> Bool {
            let abilities = agent.roles.map { RoleExplanation($0).can }
            return abilities.contains { $0.contains(.attachments) } && abilities.contains { $0.contains(.send) }
                && !abilities.contains { $0.contains(.attachments) && $0.contains(.send) }
        }

        private func quoted(_ text: String) -> String { ShownText.quoted(text) }
    }
}
