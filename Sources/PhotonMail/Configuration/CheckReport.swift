import MailCore
import Outbox
import Policy

/// What `photonmail check` prints. All text from the file is in quotes, with whatever can't be seen
/// written as `\uXXXX`.
package struct CheckReport: Sendable, Equatable {
    /// More problems than this are only counted.
    package static let problemLimit = 50

    package let text: String
    /// The file can be used. Warnings don't change that.
    package let isUsable: Bool

    /// What ``PasswordFile/states(of:)`` said.
    package enum Passwords: Sendable, Equatable {
        /// This user may not look, or there is no folder.
        case unknown
        /// In the order of the accounts.
        case states([PasswordState])
        case problem(PasswordFile.Problem)
    }

    /// What ``SignInFile/states(of:)`` said about the secrets of the providers.
    package enum ClientSecrets: Sendable, Equatable {
        case unknown
        /// In the order of the providers.
        case states([PasswordState])
        case problem(SignInFile.Problem)
    }

    /// - Parameter folderProblem: what ``DataFolder/check(_:)`` found, if the file names a folder.
    package init(
        _ check: ConfigurationCheck, folderProblem: DataFolder.Problem? = nil, passwords: Passwords = .unknown,
        clientSecrets: ClientSecrets = .unknown
    ) {
        var writer = Writer()
        isUsable = check.configuration != nil && folderProblem == nil
        let errors = check.count(.error) + (folderProblem == nil ? 0 : 1)
        var warnings = check.count(.warning)
        if let configuration = check.configuration { warnings += writer.explain(configuration, folderProblem, passwords, clientSecrets) }

        if !check.problems.isEmpty {
            writer.line("Problems in the file")
            // Errors first, in case there are too many to show.
            let sorted = check.problems.filter { $0.severity == .error } + check.problems.filter { $0.severity == .warning }
            for problem in sorted.prefix(Self.problemLimit) { writer.line("  \(problem)") }
            if sorted.count > Self.problemLimit { writer.line("  and \(sorted.count - Self.problemLimit) more") }
            writer.line()
        }
        let counts = "\(Self.count(errors, "error")), \(Self.count(warnings, "warning"))."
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
        mutating func explain(
            _ configuration: MailConfiguration, _ folderProblem: DataFolder.Problem?, _ passwords: Passwords, _ clientSecrets: ClientSecrets
        ) -> Int {
            var warnings = 0
            explain(configuration.listening, peopleAt: configuration.signIn.map { $0.address + PeoplePaths.home })
            if let folder = configuration.dataFolder {
                line("PhotonMail's own files")
                line("  Belong in the folder \(quoted(folder)), such as the passwords, the audit log and the count of recipients.")
                line("  This check changes nothing there, and never shows a password.")
                if let folderProblem { line("  error: \(folderProblem)") }
                if case .problem(let problem) = passwords {
                    line("  warning: No password can be used, because of the file \(quoted(PasswordFile.name)) there: \(problem)")
                    warnings += 1
                }
                line()
            } else if !configuration.accounts.isEmpty {
                line("PhotonMail's own files")
                line("  The file has no \"dataFolder\". PhotonMail needs one before it can connect accounts, for the audit log.")
                line()
            }
            if let signIn = configuration.signIn { warnings += explain(signIn, clientSecrets) }
            if configuration.roles.contains(where: { $0.sending != nil }) { explainSending(hasPeople: !configuration.people.isEmpty) }
            for person in configuration.people { explain(person, configuration) }
            for (index, account) in configuration.accounts.enumerated() {
                line("Account \(quoted(account.name.description))")
                if let person = account.person { line("  Belongs to \(quoted(person)). Nobody else sees its messages or can approve them.") }
                line("  Sends as \(quoted(account.address.description)) and logs in as \(quoted(account.user)).")
                switch passwords {
                case .states(let states):
                    let words = switch states[index] {
                    case .stored: "A password is stored for it."
                    case .missing: "No password is stored for it, so it can't be connected yet. Store it with photonmail set-password."
                    case .storedForOther:
                        "Its password was stored for other servers or another user name, so it isn't used. If these are right, store it again."
                    }
                    line("  \(words)")
                case .unknown: line("  This check can't see whether a password is stored for it.")
                case .problem: break
                }
                line("  IMAP: \(account.imap.name), port \(account.imap.port). SMTP: \(account.smtp.name), port \(account.smtp.port).")
                if let limit = account.limit?.recipientsPerDay {
                    line("  All agents together can send to at most \(limit) recipient\(limit == 1 ? "" : "s") in a day for this account.")
                }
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

        /// Returns how many warnings it wrote.
        private mutating func explain(_ signIn: MailConfiguration.SignInSettings, _ secrets: ClientSecrets) -> Int {
            var warnings = 0
            line("Signing in")
            line("  People open \(signIn.address)\(PeoplePaths.home) in a browser. Who isn't in \"people\" gets nowhere.")
            if case .problem(let problem) = secrets {
                line("  warning: Nobody can sign in, because of the file \(quoted(SignInFile.name)) in the folder: \(problem)")
                warnings += 1
            }
            for (index, provider) in signIn.providers.enumerated() {
                line("  Provider \(quoted(provider.name)), \(quoted(provider.issuer)), where PhotonMail is the client \(quoted(provider.clientID)).")
                line("    Register this address there: \(signIn.address)\(PeoplePaths.home)/sign-in/\(provider.name)/callback")
                if case .states(let states) = secrets {
                    line("    " + SignInFile.words(for: states[index], provider: provider.name))
                }
                let support = FreshSignInSupport(issuer: provider.issuer)
                line("    \(support == .unknown ? "" : "warning: ")\(support.words)")
                if support != .unknown { warnings += 1 }
            }
            line("  This check connects to no provider.")
            line()
            return warnings
        }

        private mutating func explain(_ person: MailConfiguration.Person, _ configuration: MailConfiguration) {
            line("Person \(quoted(person.name))")
            line("  Is who \(quoted(person.id.issuer)) calls \(quoted(person.id.subject)).")
            if person.isRevoked {
                line("  Is shut out: can't sign in, and no agent of theirs can connect.")
            }
            let accounts = configuration.accounts.filter { $0.person == person.name }.map { quoted($0.name.description) }
            line(accounts.isEmpty
                ? "  Has no account."
                : "  Has the \(accounts.count == 1 ? "account" : "accounts") \(accounts.joined(separator: ", ")), and approves the messages from there.")
            if person.isOwner {
                line("  Owns this server, so only they can turn sending on again after it was stopped. They can't see or approve the messages of others.")
            }
            line()
        }

        /// - Parameter page: where people sign in, if they can.
        private mutating func explain(_ listening: MailConfiguration.Listening?, peopleAt page: String?) {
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
            line(page == nil
                ? "  Every request needs the token of an agent."
                : "  Every request needs the token of an agent, except for the pages where people sign in.")
            let names = listening.names.map(quoted).joined(separator: ", ")
            line(names.isEmpty
                ? "  Agents have to call it localhost, or use its address."
                : "  Agents have to use \(listening.names.count == 1 ? "the name" : "one of the names") \(names). Requests for any other are refused.")
            if let tls = listening.tls {
                line("  The certificate is in \(quoted(tls.certificate)), and its private key in \(quoted(tls.privateKey)).")
                line("  This check doesn't open them. While it runs, photonmail serve uses new files within a minute.")
            }
        }

        /// The limits that are the same for every role. The times are those that the outbox uses.
        private mutating func explainSending(hasPeople: Bool) {
            let settings = MessageOutbox.Settings()
            line("Sending")
            line("  All accounts together can send to at most \(SendLimits.ceiling) recipients in a day. Nothing in the file can change that.")
            line("  Every recipient counts, also if the message then can't be sent.")
            line("  A day is the last 24 hours, not a date. Time while this machine is off doesn't count, so the limits may last longer.")
            line("  A message over a limit is refused. It doesn't wait for a better time, and too many of them stop all sending.")
            line(hasPeople
                ? "  A message that needs an approval is approved by the person whose account it is, who sees it and signs in again for it."
                : "  The file names no people, so nobody can approve a message, and only roles that need no approval can send.")
            line("  A message that needs an approval waits at most \(Self.words(settings.waitingTime)) for it, and is dropped then.")
            line("  After the approval it is sent within \(Self.words(settings.approvalTime)), or dropped.")
            line("  A restart drops all messages that wait.")
            line()
        }

        private static func words(_ time: Duration) -> String {
            let minutes = time.components.seconds / 60
            return minutes % 60 == 0 ? count(Int(minutes / 60), "hour") : count(Int(minutes), "minute")
        }

        private static func count(_ number: Int, _ word: String) -> String { CheckReport.count(number, word) }

        /// Across roles. Each role warns about itself.
        private static func combinesAttachmentsAndSending(_ agent: MailConfiguration.Agent) -> Bool {
            let abilities = agent.roles.map { RoleExplanation($0).can }
            return abilities.contains { $0.contains(.attachments) } && abilities.contains { $0.contains(.send) }
                && !abilities.contains { $0.contains(.attachments) && $0.contains(.send) }
        }

        private func quoted(_ text: String) -> String { ShownText.quoted(text) }
    }
}
