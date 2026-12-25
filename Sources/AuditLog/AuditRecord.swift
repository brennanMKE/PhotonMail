package import MailCore

/// What an agent asked for and what was decided or what came of it.
///
/// There is no field for free text, so message text, subjects, passwords and tokens have no place
/// here. The only text is the names of the agent, the account, the folder and the person, each with its own type
/// and a limit, and the addresses of a message to send.
package struct AuditRecord: Sendable, Hashable {
    /// The name of an agent, from the config. Never its token.
    package struct AgentName: Sendable, Hashable {
        package static let limit = 128
        package let text: String

        package init(_ text: String) throws(AuditLogError) {
            self.text = try checked(text, limit: Self.limit)
        }
    }

    /// The name of an account, from the config.
    package struct AccountName: Sendable, Hashable {
        package static let limit = 128
        let text: String

        package init(_ text: String) throws(AuditLogError) {
            self.text = try checked(text, limit: Self.limit)
        }
    }

    /// Somebody who signed in with a browser.
    package struct Person: Sendable, Hashable {
        /// Of the issuer, the subject and the name, each.
        package static let limit = 512
        /// From the config. `nil` for somebody who isn't in it.
        let name: String?
        /// The identity provider, and its ID for the person.
        let issuer: String
        let subject: String

        package init(name: String?, issuer: String, subject: String) throws(AuditLogError) {
            self.name = try name.map { name throws(AuditLogError) in try checked(name, limit: Self.limit) }
            self.issuer = try checked(issuer, limit: Self.limit)
            self.subject = try checked(subject, limit: Self.limit)
        }
    }

    package struct FolderName: Sendable, Hashable {
        package static let limit = 1024
        let text: String

        package init(_ text: String) throws(AuditLogError) {
            self.text = try checked(text, limit: Self.limit)
        }

        /// A name as the server sent it. Bytes that aren't UTF-8 are shown as U+FFFD.
        package init(bytes: [UInt8]) throws(AuditLogError) {
            guard bytes.count <= Self.limit else { throw .tooLong(limit: Self.limit) }
            text = String(decoding: bytes, as: UTF8.self)
        }
    }

    package enum Action: Sendable, Hashable {
        case folders, search, headers, read, attachments, label, trash, draft
        /// Watching a folder for new mail: ``Result/allowed`` when it begins, and another result when it ends.
        case watch
        /// The agent is told about new messages in a folder. One record for all that it is told of at once.
        case notify
        case move(to: FolderName)
        /// All recipients: To, Cc and Bcc. Only this action and the ones below have addresses.
        case send(to: [EmailAddress])
        /// An agent asked for a message to be sent. ``Result/allowed`` means that it went into the outbox.
        case submit(to: [EmailAddress])
        /// The owner approved a message, or turned it down.
        case approve(to: [EmailAddress])
        case reject(to: [EmailAddress])
        /// The agent took a message back.
        case cancel(to: [EmailAddress])
        /// A message waited too long.
        case expire(to: [EmailAddress])
        /// A message went because its person was taken out of the config.
        case drop(to: [EmailAddress])
        /// Somebody signed in with a browser, or tried to. It has a person, but no agent and no account.
        case signIn
        /// The server's owner turned sending on again after it was stopped. It has a person, but no agent and no account.
        case continueSending

        /// `nil` for an action that isn't about a message to send.
        var recipients: [EmailAddress]? {
            switch self {
            case .send(let people), .submit(let people), .approve(let people), .reject(let people), .cancel(let people),
                 .expire(let people), .drop(let people): people
            case .folders, .search, .headers, .read, .attachments, .label, .move, .trash, .draft, .watch, .notify, .signIn,
                 .continueSending: nil
            }
        }

        var name: String {
            switch self {
            case .folders: "folders"
            case .search: "search"
            case .headers: "headers"
            case .read: "read"
            case .attachments: "attachments"
            case .label: "label"
            case .move: "move"
            case .trash: "trash"
            case .draft: "draft"
            case .watch: "watch"
            case .notify: "notify"
            case .send: "send"
            case .submit: "submit"
            case .approve: "approve"
            case .reject: "reject"
            case .cancel: "cancel"
            case .expire: "expire"
            case .drop: "drop"
            case .signIn: "signIn"
            case .continueSending: "continueSending"
            }
        }
    }

    /// What the action is about. For a draft or a send it is the message replied to.
    package enum Subject: Sendable, Hashable {
        case account
        case folder(FolderName)
        case message(FolderName, uidValidity: UInt32, uid: UInt32)
    }

    package enum Result: Sendable, Hashable {
        /// Permitted, and about to be done.
        case allowed
        case refused(Reason)
        case done
        case failed(Reason)
        /// It may have been done, such as a send whose connection broke at the end.
        case unknown
    }

    /// Why. The first group has the same names as `Refusal` in `Policy`, which this module can't import.
    package enum Reason: Sendable, Hashable {
        /// The actions that a role can grant, as in `Policy`.
        package enum Grant: String, Sendable, Hashable, CaseIterable {
            case headers, read, attachments, label, move, trash, draft, send
        }

        case actionNotGranted(Grant)
        case otherAccount, notFound, folderNotAllowed, peopleNotAllowed, peopleUncertain
        case tooOld, dateUnknown, dateInFuture
        case destinationNotAllowed, destinationUnknown
        case noRecipients
        case tooManyRecipients(limit: Int)
        case recipientNotAllowed(position: Int)
        case notAReply
        case recipientNotInThread(position: Int)

        /// The token was withdrawn after the request was accepted.
        case tokenRevoked
        /// A limit on recipients for each hour or day.
        case sendLimitReached
        /// The stop switch is on.
        case sendingStopped
        /// Stopped before it began, by the agent or by a shutdown.
        case cancelled
        /// The owner didn't approve it, or approved another message.
        case notApproved
        /// It waited too long for the approval, or after it.
        case expired
        /// The same message is in the outbox, was sent or may have been sent.
        case alreadyTried
        /// The agent, or all agents together, have too many messages in the outbox.
        case tooManyWaiting
        /// The agent, or all agents together, watch too many folders.
        case tooManyFolders
        case ledgerUnavailable
        /// No connection, or the login failed.
        case mailServerUnavailable
        case mailServerRefused
        /// Larger than PhotonMail reads.
        case tooLarge
        /// Too odd to take apart safely.
        case unreadable
        /// The config doesn't have the person who signed in, or shuts them out.
        case unknownPerson
        /// The message is in somebody else's account, or only the server's owner may do this.
        case otherPerson
        /// The sign-in was from before the question, so it proves nothing.
        case signInTooOld
        /// The question was cancelled, asked again or too long ago.
        case signInCancelled
        /// The provider's clock is ahead, so nobody knows whether the sign-in came after the question.
        case signInInFuture
        /// It approved something already, or a later one did.
        case signInUsed
        /// It couldn't be written down that it is used, also because there are too many.
        case signInNotRecorded
        /// Sending wasn't stopped, or not any more as the owner saw it.
        case notStopped

        /// A number or a grant follows after a colon.
        var code: String {
            switch self {
            case .actionNotGranted(let grant): "actionNotGranted:\(grant.rawValue)"
            case .otherAccount: "otherAccount"
            case .notFound: "notFound"
            case .folderNotAllowed: "folderNotAllowed"
            case .peopleNotAllowed: "peopleNotAllowed"
            case .peopleUncertain: "peopleUncertain"
            case .tooOld: "tooOld"
            case .dateUnknown: "dateUnknown"
            case .dateInFuture: "dateInFuture"
            case .destinationNotAllowed: "destinationNotAllowed"
            case .destinationUnknown: "destinationUnknown"
            case .noRecipients: "noRecipients"
            case .tooManyRecipients(let limit): "tooManyRecipients:\(limit)"
            case .recipientNotAllowed(let position): "recipientNotAllowed:\(position)"
            case .notAReply: "notAReply"
            case .recipientNotInThread(let position): "recipientNotInThread:\(position)"
            case .tokenRevoked: "tokenRevoked"
            case .sendLimitReached: "sendLimitReached"
            case .sendingStopped: "sendingStopped"
            case .cancelled: "cancelled"
            case .notApproved: "notApproved"
            case .expired: "expired"
            case .alreadyTried: "alreadyTried"
            case .tooManyWaiting: "tooManyWaiting"
            case .tooManyFolders: "tooManyFolders"
            case .ledgerUnavailable: "ledgerUnavailable"
            case .mailServerUnavailable: "mailServerUnavailable"
            case .mailServerRefused: "mailServerRefused"
            case .tooLarge: "tooLarge"
            case .unreadable: "unreadable"
            case .unknownPerson: "unknownPerson"
            case .otherPerson: "otherPerson"
            case .signInTooOld: "signInTooOld"
            case .signInCancelled: "signInCancelled"
            case .signInInFuture: "signInInFuture"
            case .signInUsed: "signInUsed"
            case .signInNotRecorded: "signInNotRecorded"
            case .notStopped: "notStopped"
            }
        }
    }

    /// Seconds since 1970.
    package let time: Int64
    /// `nil` if only a person did it.
    package let agent: AgentName?
    package let account: AccountName?
    package let action: Action
    package let subject: Subject
    package let result: Result
    /// SHA-256 of a message to send with its envelope, as the ledger has it. It connects the records of one
    /// message. `nil` for other actions, and before the message was written.
    package let digest: SIMD8<UInt32>?
    /// Who did it or whom it is about, for what people do with a browser.
    package let person: Person?

    package init(
        time: Int64, agent: AgentName?, account: AccountName?, action: Action, subject: Subject, result: Result,
        digest: SIMD8<UInt32>? = nil, person: Person? = nil
    ) {
        self.time = time
        self.agent = agent
        self.account = account
        self.action = action
        self.subject = subject
        self.result = result
        self.digest = digest
        self.person = person
    }

    /// Whether the record must be on the disk itself before the action goes on, so that it also
    /// survives a power cut. Only for sending, which can't be undone, for the approval before it and for turning sending on again. Any
    /// other record is handed to the system: it survives a crash of PhotonMail, but a power cut may lose the
    /// last ones.
    package var mustReachDisk: Bool {
        switch action {
        case .send, .approve, .continueSending: true
        default: false
        }
    }
}

private func checked(_ text: String, limit: Int) throws(AuditLogError) -> String {
    guard text.utf8.count <= limit else { throw .tooLong(limit: limit) }
    return text
}
