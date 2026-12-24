import HTTPCore
package import IMAP
package import MailCore
package import Policy

/// What an agent can ask to change. Nothing here sends mail or deletes any.
package enum ChangeRequest: Sendable, Equatable {
    /// Sets or removes one flag.
    case setFlag(Flag, Bool, on: MailReference)
    case move(MailReference, to: Policy.FolderName)
    case trash(MailReference)
    case draft(DraftRequest)

    var byteCount: Int {
        switch self {
        case .setFlag(let flag, _, let reference): flag.description.utf8.count + reference.byteCount
        case .move(let reference, let folder): reference.byteCount + folder.description.utf8.count
        case .trash(let reference): reference.byteCount
        case .draft(let draft): draft.byteCount
        }
    }
}

/// A new message to save as a draft: plain text, for at least one recipient.
///
/// There is no Bcc, because a saved draft would lose it, and no sender, because that is the account's.
package struct DraftRequest: Sendable, Equatable {
    /// Most recipients in To and Cc together.
    package static let recipientLimit = 100
    package static let subjectLimit = 1000

    package let to: [OutgoingMailbox]
    package let cc: [OutgoingMailbox]
    package let subject: String
    package let text: String

    /// Throws if this can't be made into a message, so that it is known before the draft is accepted.
    package init(to: [OutgoingMailbox], cc: [OutgoingMailbox] = [], subject: String, text: String) throws(MessageError) {
        (self.to, self.cc, self.subject, self.text) = (to, cc, subject, text)
        // `Changer` can't save a draft with an address that isn't ASCII.
        guard !(to + cc).contains(where: \.needsSMTPUTF8) else { throw .malformed(.address) }
        _ = try writer(from: try OutgoingMailbox(address: "someone@example.com"), now: 0)
    }

    /// - Parameter now: seconds since 1970, for `Date`.
    func writer(from sender: OutgoingMailbox, now: Int64) throws(MessageError) -> MessageWriter {
        let domain = String(decoding: sender.address.domain, as: UTF8.self)
        let stamp = try MessageStamp(
            secondsSinceEpoch: now, messageID: MessageID("<\(Self.random())@\(domain)>"), boundary: MessageStamp.boundaryPrefix + Self.random())
        let message = OutgoingMessage(from: sender, to: to, cc: cc, subject: subject, text: text)
        return try MessageWriter(message, stamp: stamp, limits: .init(recipients: Self.recipientLimit, subjectBytes: Self.subjectLimit))
    }

    /// 128 bits from Swift's default generator, which is the system's secure one.
    private static func random() -> String { String(UInt128.random(in: 0 ... .max), radix: 16) }

    var byteCount: Int { (to + cc).reduce(subject.utf8.count + text.utf8.count + 32) { $0 + $1.address.description.utf8.count + 16 } }
}

/// What a change that was made tells the agent.
package struct ChangeReport: Sendable, Equatable {
    package enum Kind: Sendable, Equatable { case flag, move, trash, draft }

    package let kind: Kind
    /// Where the message is now. `nil` if the server didn't say, or if the role can't see that folder.
    package let message: MailReference?

    var byteCount: Int { 32 + (message?.byteCount ?? 0) }
}
