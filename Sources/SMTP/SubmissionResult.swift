package import MailTransport

/// What became of a message. There are exactly three answers.
///
/// **When it becomes uncertain.** A server takes responsibility for a message when it gets the line
/// with only a dot after it, and a connection that ends before that line discards the message (RFC 5321
/// section 4.1.1.4). So the result is:
///
/// 1. *Not sent*, whatever happens, until the final dot is handed to the transport. It is handed over
///    alone, after every byte of the message was accepted by the transport and checked.
/// 2. *Uncertain* from then on. The bytes may arrive even if the transport reports an error. Only if
///    it says that it took none of them is the message still not sent.
/// 3. Certain again once the server's whole reply was read: `250` is *accepted*, and `4xx` or `5xx` is
///    *not sent*. A lost connection, a timeout, a cancelled task or any other reply leaves it uncertain.
///
/// Nothing here sends a message again, whatever the result. Repeating after *uncertain* can deliver it
/// twice, so only the owner may decide that.
package enum SubmissionResult: Sendable, Equatable {
    /// The server took the message for every recipient. It can still bounce later.
    case accepted(ServerReply)
    case notSent(NotSent)
    case uncertain(Uncertain)

    package struct NotSent: Sendable, Equatable {
        /// Holds no text from the server, the message or an address.
        package let reason: Reason
        /// For the owner only.
        package let reply: ServerReply?

        /// Whether the same message may work later. It is never sent again automatically.
        package var isTemporary: Bool {
            switch reason {
            case .refused(_, let isTemporary): isTemporary
            case .interrupted(.connection(let error)): error != .notSecure
            case .interrupted, .notSupported, .badMessage, .badEnvelope, .messageUnavailable, .heldBack: false
            }
        }
    }

    package struct Uncertain: Sendable, Equatable {
        package let reason: Interruption
        /// For the owner only.
        package let reply: ServerReply?
    }

    package enum Reason: Sendable, Equatable {
        /// The server said no at this step, for now (`4xx`) or for good (`5xx`).
        case refused(Step, isTemporary: Bool)
        case notSupported(Feature)
        case badMessage(BodyError)
        /// An address can't be written into a command. Nothing was sent, not even the password.
        case badEnvelope(EnvelopeError)
        /// The caller couldn't give the whole message.
        case messageUnavailable
        /// `ApprovedMessage.maySend` was `false` right before the final dot.
        case heldBack
        case interrupted(Interruption)
    }

    /// Why the conversation stopped without an answer.
    package enum Interruption: Sendable, Equatable {
        case connection(MailConnectionError)
        case unreadable(ReplyError)
        /// A reply that doesn't fit the step, or one that nobody asked for.
        case unexpectedReply
        /// `submit` was called while it was already running.
        case stillRunning
        /// The message was handed over before, perhaps to another connection.
        case alreadyTaken
    }

    package enum Step: Sendable, Equatable {
        case greeting, hello, login, sender
        /// The recipient's position in the ``Envelope``.
        case recipient(Int)
        case data
        /// The message itself, after its final dot.
        case message
    }

    package enum Feature: Sendable, Equatable {
        /// `AUTH PLAIN`
        case login
        /// `SMTPUTF8`, for an address that isn't ASCII.
        case utf8Addresses
        /// The server's limit is lower than the message's size.
        case size(limit: Int)
    }
}

extension SubmissionResult {
    /// Tells `report` what this shows about the server: a problem with it, or `nil` if it works. Not called if it
    /// shows nothing. That a message was refused is no problem of the server's.
    package func tell(_ report: (ConnectionProblem?) -> Void) {
        switch self {
        case .accepted: report(nil)
        case .uncertain(let uncertain): Self.tell(report, uncertain.reason)
        case .notSent(let failure):
            switch failure.reason {
            case .interrupted(let reason): Self.tell(report, reason)
            case .refused(.login, _): report(.loginRefused)
            case .refused(.greeting, _), .refused(.hello, _): report(.turnedAway)
            case .notSupported(.login): report(.loginNotSupported)
            case .refused, .notSupported, .badMessage, .messageUnavailable, .heldBack: report(nil)
            case .badEnvelope: break
            }
        }
    }

    private static func tell(_ report: (ConnectionProblem?) -> Void, _ reason: Interruption) {
        switch reason {
        // PhotonMail stops.
        case .connection(.cancelled), .stillRunning, .alreadyTaken: break
        case .connection(let error): report(ConnectionProblem(error))
        case .unreadable, .unexpectedReply: report(.unexpectedAnswer)
        }
    }
}

/// A server's answer. Printing it shows only the numbers.
package struct ServerReply: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// Most characters (Unicode scalars) that are kept.
    package static let textLimit = 500

    package let code: Int
    package let status: EnhancedStatus?
    /// The server's own words. **For the owner only, never for an agent:** it is text from outside, and
    /// can have control characters.
    package let ownerText: String

    init(_ reply: Reply) {
        code = reply.code
        status = reply.status
        let text = reply.lines.map { $0.string(in: reply.bytes) }.joined(separator: "\n")
        ownerText = String(String.UnicodeScalarView(text.unicodeScalars.prefix(Self.textLimit)))
    }

    package var description: String { "ServerReply(\(code)" + (status.map { " \($0)" } ?? "") + ")" }
    package var debugDescription: String { description }
    package var customMirror: Mirror { Mirror(self, children: ["code": code]) }
}
