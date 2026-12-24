import HTTPCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Why there is no password for an account. It can't hold any text, so nothing secret gets out with it.
package enum PasswordProblem: Error, Sendable, Hashable, CustomStringConvertible {
    /// None is stored for this account.
    case missing
    /// It was stored for another server or user name than the account has now.
    case storedForOther
    /// Others could read or change it, so it isn't used.
    case notPrivate
    /// Where it is stored can't be understood.
    case damaged
    /// Where it is stored can't be reached now.
    case unavailable
    /// It didn't come in time.
    case timedOut
    /// It is empty, too long, or has a line break in it.
    case unusable

    package var description: String {
        switch self {
        case .missing: "there is no password for it. Store one with photonmail set-password"
        case .storedForOther:
            "its password was stored for another server or user name, so it isn't sent there. If the configuration is right, store it again "
                + "with photonmail set-password"
        case .notPrivate: "no password is used, because others may have access to the file with the passwords. photonmail check says what is wrong"
        case .damaged: "the file with the passwords is damaged. photonmail check says what to do"
        case .unavailable: "its password can't be read now"
        case .timedOut: "its password didn't come in time"
        case .unusable: "its password is empty, too long or has a line break"
        }
    }
}

/// Why a mail server can't be used, for the owner.
///
/// It has no text from the server, because a server can repeat whatever it was sent, also a password.
package enum ConnectionProblem: Error, Sendable, Hashable, CustomStringConvertible {
    case password(PasswordProblem)
    /// The system has no address for the server's name.
    case unknownServer
    /// The system doesn't trust the certificate, or it is for another name.
    case certificateRefused
    /// The system accepted the certificate, but the server's name isn't in it.
    case otherName
    /// Any other failure to agree on TLS.
    case tls(code: Int32)
    case system(code: Int32)
    case timedOut
    case connectionLost
    /// The connection isn't protected by TLS.
    case notSecure
    /// There is no TLS client for mail on this system yet (docs/TLS-CLIENT.md).
    case noTLSClient
    case loginRefused
    /// The server offers no login that PhotonMail knows.
    case loginNotSupported
    /// The server turned the connection away before the login.
    case turnedAway
    case unexpectedAnswer

    package var description: String {
        switch self {
        case .password(let problem): problem.description
        case .unknownServer: "the server's name isn't known"
        case .certificateRefused: "the server's certificate isn't trusted, or is for another name"
        case .otherName: "the server's certificate is for another name"
        case .tls(let code): "no protected connection was possible (code \(code))"
        case .system(let code) where code > 0: "can't connect: \(String(cString: strerror(code)))"
        case .system(let code): "can't connect (code \(code))"
        case .timedOut: "the server didn't answer in time"
        case .connectionLost: "the connection broke"
        case .notSecure: "the connection has no TLS"
        case .noTLSClient: "PhotonMail can't make TLS connections to mail servers on this system yet"
        case .loginRefused: "the server refused the login"
        case .loginNotSupported: "the server offers no login that PhotonMail can use"
        case .turnedAway: "the server turned the connection away"
        case .unexpectedAnswer: "the server gave an answer that PhotonMail doesn't understand"
        }
    }

    /// What an error of a transport, a ``MailConnection`` or a password means here.
    package init(_ error: any Error) {
        switch error {
        case let problem as ConnectionProblem: self = problem
        case let problem as PasswordProblem: self = .password(problem)
        case let error as MailConnectionError:
            self = switch error {
            case .notSecure: .notSecure
            case .timedOut: .timedOut
            case .connectionLost, .cancelled: .connectionLost
            }
        case TransportError.timedOut: self = .timedOut
        case TransportError.failed(let code): self.init(code: code)
        default: self = .connectionLost
        }
    }

    /// The codes of `errno`, DNS Service Discovery and Secure Transport don't overlap.
    private init(code: Int32) {
        self = switch code {
        // A bad, unknown, expired or not yet valid certificate, one without a trusted root, or another name.
        case -9815 ... -9812, -9808, -9807, -9843: .certificateRefused
        case -9899 ... -9800: .tls(code: code)
        case -65569 ... -65536: .unknownServer
        case ETIMEDOUT: .timedOut
        default: .system(code: code)
        }
    }
}
