package import AuditLog
package import HTTPCore
package import MailCore
import Synchronization

/// Proof that the owner approved one exact message. ``MessageOutbox/approve(_:)`` uses it up.
///
/// **Who may make one.** Only code that has just made sure that the owner, a person, saw this message's
/// ``MessagePreview`` and agreed to it. No agent, no HTTP request with an agent's token, no timer and no
/// setting may lead to one. The proof is a fresh sign-in at the person's identity provider, for exactly this message.
///
/// **Only `OwnerDecisions` in `PhotonMail` makes one,** in one place, and `SendLedger.resume()` is called only there too.
/// `scripts/check_rules.py` fails otherwise. Tests of this module play the owner; no others do.
package struct OwnerProof: ~Copyable, Sendable {
    let id: OutboxID
    let digest: MessageDigest
    /// Who approved it, for the audit log.
    let person: AuditRecord.Person

    /// Read the rule above before calling this.
    package init(id: OutboxID, digest: MessageDigest, person: AuditRecord.Person) {
        self.person = person
        self.id = id
        self.digest = digest
    }
}

/// A message that may be sent once, now. `SMTP` accepts nothing else.
///
/// Only the outbox makes one, right after all checks, and only with a permit from the ledger. It can't be
/// copied, and its content can be taken only once.
package struct ApprovedMessage: ~Copyable, Sendable {
    package struct Content: Sendable {
        package let sender: EmailAddress
        /// To, Cc and Bcc.
        package let recipients: [EmailAddress]
        package let bytes: ByteBuffer
    }

    private let message: FinalMessage
    private let permit: SendPermit
    private let isAllowed: @Sendable () -> Bool
    private let isTaken = Atomic(false)

    init(_ message: FinalMessage, permit: consuming SendPermit, isAllowed: @escaping @Sendable () -> Bool) {
        self.message = message
        self.permit = permit
        self.isAllowed = isAllowed
    }

    /// Returns `nil` from the second call on, so that nobody sends it again after a failure.
    package func take() -> Content? {
        guard !isTaken.exchange(true, ordering: .acquiringAndReleasing) else { return nil }
        return Content(sender: message.sender, recipients: message.recipients, bytes: message.bytes)
    }

    /// Check it right before the step after which the server has the message, and don't take that step if it
    /// is `false`. It asks for the stop switch, the ledger, the role, the token and a cancellation. Doesn't
    /// wait.
    package var maySend: Bool {
        guard isAllowed() else { return false }
        return permit.maySend
    }

    consuming func finish(_ outcome: SendOutcome) async throws(LedgerError) { try await permit.finish(outcome) }
}

/// What became of a message that was handed over for sending.
package enum Delivery: Sendable, Equatable {
    package enum Failure: Sendable, Equatable {
        /// ``ApprovedMessage/maySend`` was `false`.
        case heldBack
        case serverUnavailable
        case serverRefused
        /// The message or an address can't be sent as it is.
        case badMessage
    }

    /// The server took it.
    case sent
    /// It is certain that nobody got it.
    case notSent(Failure)
    /// It may have been sent.
    case unknown

    var outcome: SendOutcome {
        switch self {
        case .sent: .sent
        case .notSent: .notSent
        case .unknown: .unknown
        }
    }
}

/// Hands one message to a server. `MessageDelivery` in `SMTP` does it; this module can't import that.
package protocol MessageSender {
    /// Sends the message at most once and says what became of it. If in doubt, that is ``Delivery/unknown``.
    nonisolated(nonsending) func send(_ message: borrowing ApprovedMessage) async -> Delivery
    /// Called once the result is written down. What happens here doesn't change it.
    nonisolated(nonsending) func quit() async
}
