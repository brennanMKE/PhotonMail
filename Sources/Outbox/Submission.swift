package import AuditLog
package import HTTPCore
package import MailCore
package import Policy

/// Who asks to send a message.
package struct Submitter: Sendable, Hashable {
    package let agent: AuditRecord.AgentName
    /// The ID of the token that the agent used, never the token.
    package let tokenID: String
    package let account: Policy.AccountName

    package init(agent: AuditRecord.AgentName, tokenID: String, account: Policy.AccountName) {
        self.agent = agent
        self.tokenID = tokenID
        self.account = account
    }
}

/// What a submitter may do right now.
package struct SendAuthority: Sendable {
    package let role: Role
    package let accountLimit: AccountLimit

    package init(role: Role, accountLimit: AccountLimit) {
        self.role = role
        self.accountLimit = accountLimit
    }
}

/// A message that an agent wants to send.
package struct Submission: Sendable {
    package let submitter: Submitter
    /// `from` must come from the account's configuration, never from the agent.
    package let message: OutgoingMessage
    /// The content of each attachment, in the order of `message.attachments`.
    package let contents: [ByteBuffer]
    /// Whether it answers another message. The role is checked with this at each step.
    package let composition: Composition
    /// The message replied to, for the audit log, or the account.
    package let subject: AuditRecord.Subject
    /// Make it from the operation's ID, so that a repeated command gives the same bytes. The ledger then
    /// refuses to send them twice.
    package let stamp: MessageStamp
    /// The command that it came with. The ledger lets each send once.
    package let operation: SubmittedOperation
    /// Hears what becomes of the message, once the outbox has taken it. Called without a lock, by whichever task
    /// caused it, so it must return at once and must not call the outbox.
    package let report: @Sendable (Progress) -> Void

    package init(
        submitter: Submitter, message: OutgoingMessage, contents: [ByteBuffer] = [], composition: Composition = .new,
        subject: AuditRecord.Subject = .account, stamp: MessageStamp, operation: SubmittedOperation,
        report: @escaping @Sendable (Progress) -> Void = { _ in }
    ) {
        self.submitter = submitter
        self.message = message
        self.contents = contents
        self.composition = composition
        self.subject = subject
        self.stamp = stamp
        self.operation = operation
        self.report = report
    }
}

/// What became of a message in the outbox.
package enum Progress: Sendable, Equatable {
    /// How it left the outbox. The reason for not sending it is only in the audit log, because it is for the
    /// owner.
    package enum Ending: Sendable, Equatable, CaseIterable {
        case sent
        /// It is certain that nobody got it.
        case notSent
        /// It may have been sent.
        case unknown
        /// It waited too long, for the approval or after it.
        case expired
        /// Its agent took it back in time.
        case cancelled
        /// The owner turned it down.
        case rejected
    }

    /// ``MessageOutbox/send(_:through:)`` may be called. At most once.
    case ready(OutboxID)
    /// Exactly once. The audit log has it already, if it can be written. A `ready` that comes after it, from
    /// another task, means nothing.
    case ended(Ending)
}

/// A message in the outbox. Random, and never used again.
package struct OutboxID: Sendable, Hashable, CustomStringConvertible {
    private let words: SIMD2<UInt64>

    init() { words = SIMD2(.random(in: 0 ... .max), .random(in: 0 ... .max)) }

    /// 32 hexadecimal digits.
    package var description: String {
        [words[0], words[1]].map { word in
            let digits = String(word, radix: 16)
            return String(repeating: "0", count: 16 - digits.count) + digits
        }.joined()
    }
}

/// Why a message isn't sent, or isn't taken into the outbox. Holds no text from the message.
///
/// It is for the owner. An agent may only be told the `answer` of a ``role(_:)`` refusal.
package enum OutboxRefusal: Error, Sendable, Equatable {
    /// There is no such message, or no longer.
    case notFound
    /// It waits for the owner. It stays in the outbox.
    case notApproved
    /// The role lost its exemption after the message was submitted.
    case approvalNowNeeded
    /// It is being sent, or its approval was used.
    case alreadyUsed
    /// It waited too long for an approval, or for being sent after it.
    case expired
    /// The approval is for other bytes or other recipients.
    case otherMessage
    case cancelled
    /// The token was revoked, or the agent has no role for the account any more.
    case notAuthorized
    case role(Refusal)
    case message(MessageError)
    /// It names a thread but isn't a reply, so nobody checked the message it answers.
    case threadWithoutReply
    /// Our own reader doesn't find in the bytes what was asked for.
    case unreadable
    case tooManyWaiting
    /// The same bytes for the same recipients, or a message of the same command, are in the outbox.
    case alreadyWaiting
    /// A limit, the stop switch, or trouble with the ledger.
    case ledger(SendRefusal)
    /// Without an audit record nothing is done.
    case notRecorded(AuditLogError)
}

extension OutboxRefusal {
    /// `nil` if the audit log itself is the trouble.
    var auditReason: AuditRecord.Reason? {
        switch self {
        case .notFound: .notFound
        case .notApproved, .approvalNowNeeded, .otherMessage: .notApproved
        case .alreadyUsed, .alreadyWaiting, .ledger(.alreadyTried), .ledger(.repeated), .ledger(.keyReused): .alreadyTried
        case .expired: .expired
        case .cancelled: .cancelled
        case .notAuthorized: .tokenRevoked
        case .role(let refusal): AuditRecord.Reason(refusing: refusal)
        case .message(.messageTooLarge): .tooLarge
        case .message, .threadWithoutReply, .unreadable, .ledger(.duplicateRecipient): .unreadable
        case .tooManyWaiting: .tooManyWaiting
        case .ledger(.stopped): .sendingStopped
        case .ledger(.overLimit): .sendLimitReached
        case .ledger(.noRecipients): .noRecipients
        case .ledger(.ledger): .ledgerUnavailable
        case .notRecorded: nil
        }
    }
}

extension AuditRecord.Reason {
    /// The only place that says which reason is which. It is here because `AuditLog` can't import `Policy`.
    package init(refusing refusal: Refusal) {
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
    fileprivate init(_ action: Action) {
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
