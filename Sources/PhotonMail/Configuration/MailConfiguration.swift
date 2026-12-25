package import AgentInterface
package import MailCore
package import Outbox
package import Policy

/// Who may do what with which mail, from the owner's file. docs/CONFIGURATION.md describes the file.
///
/// It exists only if the whole file is right. It holds no secrets.
package struct MailConfiguration: Sendable, Equatable {
    /// The only version of the file so far.
    package static let version = 1

    package struct Server: Sendable, Equatable {
        /// The name that its certificate must have.
        package let name: String
        package let port: UInt16
    }

    package struct Account: Sendable, Equatable {
        package let name: AccountName
        /// The sender of its mail.
        package let address: EmailAddress
        /// The name to log in with.
        package let user: String
        package let imap: Server
        package let smtp: Server
        /// For all agents together. `nil` only if no role may send for the account.
        package let limit: AccountLimit?
        /// The name of the person whose account it is. `nil` exactly if the file names no people.
        package var person: String? = nil
    }

    /// Somebody who signs in with a browser. It is always a person at an identity provider and never an email address,
    /// because an address can pass to somebody else.
    package struct Person: Sendable, Equatable {
        package let name: String
        package let id: PersonID
        /// The owner of the server. That gives no access to the mail of others.
        package let isOwner: Bool
        /// Shut out, with their agents. It is in the file only so that their accounts can stay there.
        package let isRevoked: Bool

        /// The same human under the same name. Being the owner of the server is another matter.
        func isSame(as other: Person) -> Bool { name == other.name && id == other.id }
    }

    /// How people sign in.
    package struct SignInSettings: Sendable, Equatable {
        package struct Provider: Sendable, Equatable {
            /// In PhotonMail's own addresses.
            package let name: String
            package let issuer: String
            package let clientID: String
        }

        /// PhotonMail's own, as browsers show it, such as `https://mail.example.com:8443`.
        package let address: String
        package let providers: [Provider]
    }

    package struct Agent: Sendable, Equatable {
        package let name: String
        /// At most one for each account, so what the agent may do there is written in one place.
        package let roles: [Role]
        /// Those that work. They are hashes, so they are no secret.
        package let tokens: [StoredToken]
        /// The IDs of those that don't work any more.
        package let revokedTokens: [String]

        package init(name: String, roles: [Role], tokens: [StoredToken] = [], revokedTokens: [String] = []) {
            (self.name, self.roles, self.tokens, self.revokedTokens) = (name, roles, tokens, revokedTokens)
        }
    }

    /// Where `photonmail serve` answers. If ``isLoopback`` is false, there are files for TLS, at least
    /// one name and at least one token that works: anything less is an error in the file.
    package struct Listening: Sendable, Equatable {
        /// Paths as they are in the file. One that isn't absolute starts at the folder of the file.
        package struct TLSFiles: Sendable, Equatable {
            package let certificate: String
            package let privateKey: String

            package init(certificate: String, privateKey: String) {
                (self.certificate, self.privateKey) = (certificate, privateKey)
            }
        }

        /// An IPv4 or IPv6 address in its usual form.
        package let address: String
        /// 0 picks a free one.
        package let port: UInt16
        /// Only programs on this machine can connect.
        package let isLoopback: Bool
        /// The only ones accepted in `Host`, in lower case. If there are none, ``AccessRules`` decide.
        package let names: [String]
        package let tls: TLSFiles?
    }

    /// Each in the order of the file.
    package let groups: [PeopleGroup]
    package let accounts: [Account]
    package let roles: [Role]
    package let agents: [Agent]
    /// `nil` if the file doesn't say. Then it can only be checked.
    package let listening: Listening?
    /// Where PhotonMail keeps its own files, such as the send ledger: an absolute path, without `/` at its end.
    /// `nil` only if no role may send. ``DataFolder`` checks what is there.
    package let dataFolder: String?
    /// Empty if the file names none. Then nobody can approve a message.
    package var people: [Person] = []
    /// `nil` if nobody can sign in. It is there if there are people.
    package var signIn: SignInSettings? = nil

    /// The people whose accounts the agent has roles for. The reader makes sure that there is at most one.
    package func person(of agent: Agent) -> Person? {
        let names = Set(agent.roles.compactMap { role in accounts.first { $0.name == role.account }?.person })
        return people.first { names.contains($0.name) }
    }
}

/// Who somebody is: an identity provider, and its ID for the person. Another provider may have the same ID for somebody
/// else.
package struct PersonID: Sendable, Hashable {
    package let issuer: String
    package let subject: String

    package init(issuer: String, subject: String) { (self.issuer, self.subject) = (issuer, subject) }

    /// Compares bytes. `==` of two texts takes some that differ as equal, such as `K` and the sign for kelvin.
    package static func == (one: PersonID, other: PersonID) -> Bool {
        one.issuer.utf8.elementsEqual(other.issuer.utf8) && one.subject.utf8.elementsEqual(other.subject.utf8)
    }

    package func hash(into hasher: inout Hasher) {
        for text in [issuer, subject] {
            hasher.combine(text.utf8.count)
            for byte in text.utf8 { hasher.combine(byte) }
        }
    }
}

/// Something wrong with the file, or worth a look.
package struct ConfigurationProblem: Sendable, Equatable, CustomStringConvertible {
    package enum Severity: String, Sendable {
        /// The file can't be used.
        case error
        case warning
    }

    package let severity: Severity
    /// Counted from 1.
    package let line: Int
    /// Counted from 1, in Unicode code points.
    package let column: Int
    /// The keys that lead there, such as `roles.support.folders[0]`. Empty for the whole file.
    package let path: String
    /// Safe to show. Never has the value of a key that looks like a secret.
    package let message: String

    package var description: String {
        "\(severity.rawValue): line \(line), column \(column)\(path.isEmpty ? "" : ", \(path)"): \(message)"
    }
}

/// What reading a file gave.
package struct ConfigurationCheck: Sendable, Equatable {
    /// `nil` exactly if there is an error.
    package let configuration: MailConfiguration?
    /// In the order of the file.
    package let problems: [ConfigurationProblem]

    package func count(_ severity: ConfigurationProblem.Severity) -> Int {
        problems.count { $0.severity == severity }
    }
}

extension MailConfiguration {
    /// Reads and checks the whole file. It does no I/O.
    ///
    /// - Parameter isServing: The file is for a program that serves already. Then it may have no token
    ///   that works, wherever other machines can reach the address: nobody gets in, and keeping
    ///   a token that the owner took out would be worse. To start like that is a mistake.
    package static func check(_ bytes: Span<UInt8>, isServing: Bool = false) -> ConfigurationCheck {
        var reader = ConfigurationReader(isServing: isServing)
        let configuration = reader.read(bytes)
        return ConfigurationCheck(configuration: configuration, problems: reader.problems(in: bytes))
    }
}
