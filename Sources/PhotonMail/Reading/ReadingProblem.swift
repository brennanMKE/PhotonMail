import AuditLog
import IMAP
import MailCore
import MailTransport
import Policy

/// Why a command gave nothing: what the owner's log says, and what the agent is told.
///
/// The two differ on purpose. The log says that a message was outside the role; the agent hears that it
/// wasn't found.
struct ReadingProblem: Error, Equatable {
    /// All that an agent can be told. None of it is text from a server or from mail.
    enum Answer: Equatable {
        case refused(Refusal.Answer)
        /// The folder's messages have new UIDs.
        case searchAgain
        case tooLarge(limit: Int)
        case unreadable
        case mailServerRefused
        case mailServerUnavailable
        case stopped
        /// Why a change to a message that the role can see wasn't made, in our own words.
        case notChanged(String)
        /// Something here is broken, such as the audit log.
        case internalError
    }

    let result: AuditRecord.Result
    let answer: Answer

    init(result: AuditRecord.Result, answer: Answer) {
        self.result = result
        self.answer = answer
    }

    init(_ refusal: Refusal) { self.init(result: .refused(.init(refusal)), answer: .refused(refusal.answer)) }

    init(_ error: any Error) {
        switch error {
        case let error as ReadingProblem: self = error
        case let error as Refusal: self.init(error)
        case let error as ReadingError: self.init(error)
        case let error as SessionError: self.init(error)
        case let error as MailboxError: self.init(error)
        case is CancellationError: self.init(result: .failed(.cancelled), answer: .stopped)
        // The server lacks something, or a value can't be sent to it.
        case is CommandRefusal, is CommandValueError: self.init(result: .failed(.mailServerRefused), answer: .mailServerRefused)
        // Only the account's own address or the clock can cause this: the rest was checked before.
        case is MessageError: self.init(result: .failed(.unreadable), answer: .internalError)
        default: self.init(result: .failed(.mailServerUnavailable), answer: .mailServerUnavailable)
        }
    }

    private init(_ error: ReadingError) {
        switch error {
        case .notFound: self.init(Refusal.notFound)
        case .folderRebuilt: self.init(result: .failed(.notFound), answer: .searchAgain)
        case .refused: self.init(result: .failed(.mailServerRefused), answer: .mailServerRefused)
        case .unreadable: self.init(result: .failed(.unreadable), answer: .unreadable)
        case .tooLarge(let limit): self.init(result: .failed(.tooLarge), answer: .tooLarge(limit: limit))
        // Only a list of folders can be too long here.
        case .tooMany: self.init(result: .failed(.tooLarge), answer: .unreadable)
        }
    }

    private init(_ error: SessionError) {
        switch error {
        case .cancelled: self.init(result: .failed(.cancelled), answer: .stopped)
        case .folderRebuilt: self.init(result: .failed(.notFound), answer: .searchAgain)
        case .closedByServer, .connectionLost, .timedOut, .notSecure, .unreadable, .protocolViolation, .closed:
            self.init(result: .failed(.mailServerUnavailable), answer: .mailServerUnavailable)
        }
    }

    private init(_ error: MailboxError) {
        switch error {
        // The server's words stay here.
        case .loginFailed, .cannotConnect, .waiting, .busy:
            self.init(result: .failed(.mailServerUnavailable), answer: .mailServerUnavailable)
        case .closed: self.init(result: .failed(.cancelled), answer: .stopped)
        }
    }

    /// The same problem for a message that the role may not be able to see. The agent is told what it
    /// would be told about a message that doesn't exist.
    var hidden: ReadingProblem { ReadingProblem(result: result, answer: .refused(.notFound)) }

    /// - Parameter role: the agent's, if it has one. The text depends on it, never on the mailbox.
    func workError(for role: Role?) -> MailWorkError {
        switch answer {
        case .refused(let refusal): .refused(Self.text(refusal, role))
        case .searchAgain: .failed("The folder was rebuilt, so this reference is no longer valid. Search again.")
        case .tooLarge(let limit): .failed("This is larger than PhotonMail reads, which is \(limit) bytes.")
        case .unreadable: .failed("This can't be read safely.")
        case .mailServerRefused: .failed("The mail server refused this.")
        case .mailServerUnavailable: .failed("The mail server can't be used now. Try again later.")
        case .stopped: .failed("This was stopped before it was done.")
        case .notChanged(let text): .failed(text)
        case .internalError: .failed("PhotonMail can't do this now. The owner has to look at it.")
        }
    }

    private static func text(_ refusal: Refusal.Answer, _ role: Role?) -> String {
        switch refusal {
        case .notFound:
            "Not found, or outside what this role can see. It can see \(role?.scope ?? "nothing here"). "
                + "Say so, and don't answer from other mail instead."
        case .actionNotGranted(let action): "This role doesn't allow \"\(action.rawValue)\"."
        // Only sending is refused for these.
        case .noRecipients, .tooManyRecipients, .recipientNotAllowed, .notAReply, .recipientNotInThread: "This isn't allowed."
        }
    }
}

extension Role {
    /// What the role can see, in words. All of it is from the owner's configuration.
    fileprivate var scope: String {
        let shown = 10
        func list(_ names: [String], none: String) -> String {
            guard !names.isEmpty else { return none }
            // Sorted by bytes, so that the text is the same each time.
            let sorted = names.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
            let more = names.count > shown ? " and \(names.count - shown) more" : ""
            return sorted.prefix(shown).map { "\"\($0)\"" }.joined(separator: ", ") + more
        }
        let folderText = switch folders {
        case .any: "every folder"
        case .only(let names): "these folders: " + list(names.map(\.description), none: "none")
        }
        let peopleText = switch people {
        case .anyone: ""
        case .only(let groups): "; only mail with these groups: " + list(groups.map(\.name), none: "none")
        }
        let ageText = switch age {
        case .any: ""
        case .atMost(let seconds) where seconds % 86_400 == 0: "; only mail of the last \(seconds / 86_400) days"
        case .atMost(let seconds): "; only mail of the last \(seconds) seconds"
        }
        return folderText + peopleText + ageText
    }
}

extension AuditRecord.Reason {
    init(_ refusal: Refusal) {
        self = switch refusal {
        case .actionNotGranted(let action): .actionNotGranted(.init(action))
        case .otherAccount: .otherAccount
        case .notFound: .notFound
        case .folderNotAllowed: .folderNotAllowed
        case .peopleNotAllowed: .peopleNotAllowed
        case .peopleUncertain: .peopleUncertain
        case .tooOld: .tooOld
        case .dateUnknown: .dateUnknown
        case .dateInFuture: .dateInFuture
        case .destinationNotAllowed: .destinationNotAllowed
        case .destinationUnknown: .destinationUnknown
        case .noRecipients: .noRecipients
        case .tooManyRecipients(let limit): .tooManyRecipients(limit: limit)
        case .recipientNotAllowed(let position): .recipientNotAllowed(position: position)
        case .notAReply: .notAReply
        case .recipientNotInThread(let position): .recipientNotInThread(position: position)
        }
    }
}

extension AuditRecord.Reason.Grant {
    init(_ action: Action) {
        self = switch action {
        case .headers: .headers
        case .read: .read
        case .attachments: .attachments
        case .label: .label
        case .move: .move
        case .trash: .trash
        case .draft: .draft
        case .send: .send
        }
    }
}
