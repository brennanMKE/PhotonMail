package import AuditLog
package import MailCore
package import Policy

/// SHA-256 of the exact bytes of a message together with its list of recipients. The caller makes it.
package struct MessageDigest: Sendable, Hashable {
    package let words: SIMD8<UInt32>

    package init(_ words: SIMD8<UInt32>) { self.words = words }
}

/// How many recipients an account may send to in a day, for all agents together.
package struct AccountLimit: Sendable, Hashable {
    package static let standard = AccountLimit(checked: 100)
    package let recipientsPerDay: Int

    private init(checked number: Int) { recipientsPerDay = number }

    /// `nil` unless it is from 1 to the ceiling for the whole service.
    package init?(recipientsPerDay number: Int) {
        guard (1...SendLimits.ceiling).contains(number) else { return nil }
        recipientsPerDay = number
    }
}

/// One exact message that somebody wants to send now.
package struct PermitRequest: Sendable {
    package let agent: AuditRecord.AgentName
    package let account: AccountName
    package let digest: MessageDigest
    /// To, Cc and Bcc together. They are counted, but not written into the ledger.
    package let recipients: [EmailAddress]
    /// From the agent's role, as it is now.
    package let limits: SendLimits
    package let accountLimit: AccountLimit
    package let operation: SubmittedOperation

    package init(
        agent: AuditRecord.AgentName, account: AccountName, digest: MessageDigest, recipients: [EmailAddress],
        limits: SendLimits, accountLimit: AccountLimit, operation: SubmittedOperation
    ) {
        self.agent = agent
        self.account = account
        self.digest = digest
        self.recipients = recipients
        self.limits = limits
        self.accountLimit = accountLimit
        self.operation = operation
    }
}

/// How a permit ended.
package enum SendOutcome: String, Sendable, Hashable, CaseIterable {
    /// The server took the message.
    case sent
    /// It is certain that nobody got it. **The recipients still count.**
    case notSent
    /// It may have been sent. Only the owner may decide to send it again.
    case unknown
}

/// Why there is no permit. The message must not wait for a better moment: over a limit means refused.
package enum SendRefusal: Error, Sendable, Hashable {
    package enum Limit: Sendable, Hashable { case message, agentHour, agentDay, accountDay, serviceDay }

    /// The stop switch is on.
    case stopped
    case overLimit(Limit)
    case noRecipients
    /// The same address again. `SMTP` refuses it too.
    case duplicateRecipient(index: Int)
    /// This exact message had a permit already. `nil` if that one is still open.
    case alreadyTried(SendOutcome?)
    /// The same command sent its message already, or may have. `nil` if its permit is still open.
    case repeated(SendOutcome?, submitted: Int64)
    /// The same key had a permit for another message.
    case keyReused
    case ledger(LedgerError)
}

/// Why the ledger can't be used. Nothing may be sent then.
package enum LedgerError: Error, Sendable, Hashable {
    package enum Step: Sendable, Hashable {
        case openFolder, lock, openFile, inspect, read, create, write, forceToDisk, rename, remove
    }

    package enum Damage: Sendable, Hashable {
        case tooLarge
        /// The file doesn't start as a ledger of a known version.
        case start
        /// Lines are counted from 1.
        case line(Int)
        /// The file ends before the part that was written as a whole.
        case incomplete
    }

    /// Too many calls are waiting, or the ledger has stopped.
    case notAccepted
    /// There is no ledger. It may have been deleted, so it is never made again by itself.
    case missing
    /// ``SendLedger/create(folder:)`` never replaces a ledger.
    case alreadyExists
    /// The folder and the file must belong to this user, and others must have no access.
    case notPrivate
    /// Another process has the ledger.
    case inUse
    /// The folder or the file was replaced or changed while in use.
    case replaced
    /// The file is older than what this process wrote, or another ledger.
    case olderCopy
    case damaged(Damage)
    case system(Step, code: Int32)
}

/// What the owner can see.
package struct LedgerStatus: Sendable, Hashable {
    package struct UnknownSend: Sendable, Hashable {
        package let agent: String
        package let account: String
        package let digest: MessageDigest
        package let recipientCount: Int
        /// When the permit was given, in seconds since 1970 by the machine's clock. For showing only.
        package let time: Int64
    }

    /// Why sending is stopped, or `nil` if it isn't.
    package let stop: StopReason?
    /// Recipients of the whole service that count for the day now.
    package let countedToday: Int
    /// Messages that may have been sent, oldest first. They are listed as long as the ledger remembers them.
    package let unknown: [UnknownSend]
}

package enum StopReason: String, Sendable, Hashable, CaseIterable {
    case owner
    /// Agents ran into limits again and again.
    case limits
}
