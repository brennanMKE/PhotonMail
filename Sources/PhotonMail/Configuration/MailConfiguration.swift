package import MailCore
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
    }

    package struct Agent: Sendable, Equatable {
        package let name: String
        /// At most one for each account, so what the agent may do there is written in one place.
        package let roles: [Role]
    }

    /// Each in the order of the file.
    package let groups: [PeopleGroup]
    package let accounts: [Account]
    package let roles: [Role]
    package let agents: [Agent]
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
    package static func check(_ bytes: Span<UInt8>) -> ConfigurationCheck {
        var reader = ConfigurationReader()
        let configuration = reader.read(bytes)
        return ConfigurationCheck(configuration: configuration, problems: reader.problems(in: bytes))
    }
}
