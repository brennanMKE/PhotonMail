package import MailCore

/// A message that an agent wants to send: plain text, new or as a reply.
///
/// There is no sender, because that is the account's, and nothing for a header line. For a reply, PhotonMail
/// takes `In-Reply-To` and `References` from the message that it answers.
package struct SubmissionRequest: Sendable, Equatable {
    package let to: [OutgoingMailbox]
    package let cc: [OutgoingMailbox]
    package let bcc: [OutgoingMailbox]
    package let subject: String
    package let text: String
    /// The message that this answers.
    package let original: MailReference?

    /// Throws if this can't be made into a message, so that it is known before the command is accepted.
    package init(
        to: [OutgoingMailbox], cc: [OutgoingMailbox] = [], bcc: [OutgoingMailbox] = [], subject: String, text: String,
        answering original: MailReference? = nil
    ) throws(MessageError) {
        (self.to, self.cc, self.bcc, self.subject, self.text, self.original) = (to, cc, bcc, subject, text, original)
        let stamp = try MessageStamp(secondsSinceEpoch: 0, messageID: MessageID("<x@example.com>"), boundary: "=_x")
        _ = try MessageWriter(
            message(from: try OutgoingMailbox(address: "someone@example.com"), thread: nil), stamp: stamp,
            limits: .init(recipients: DraftRequest.recipientLimit, subjectBytes: DraftRequest.subjectLimit))
    }

    func message(from sender: OutgoingMailbox, thread: ReplyThread?) -> OutgoingMessage {
        OutgoingMessage(from: sender, to: to, cc: cc, bcc: bcc, subject: subject, text: text, thread: thread)
    }

    var recipients: [EmailAddress] { (to + cc + bcc).map(\.address) }

    var byteCount: Int {
        (to + cc + bcc).reduce(subject.utf8.count + text.utf8.count + 64 + (original?.byteCount ?? 0)) {
            $0 + $1.address.description.utf8.count + 16
        }
    }

    /// SHA-256 of all of it. Two requests with the same one are the same request.
    var fingerprint: SIMD8<UInt32> {
        var bytes: [UInt8] = []
        func add(_ number: Int) { for shift in stride(from: 56, through: 0, by: -8) { bytes.append(UInt8(truncatingIfNeeded: number >> shift)) } }
        // The length before each part keeps ("ab", "c") apart from ("a", "bc").
        func add(_ part: some Collection<UInt8>) {
            add(part.count)
            bytes += part
        }
        for list in [to, cc, bcc] {
            add(list.count)
            for mailbox in list { add(mailbox.address.description.utf8) }
        }
        add(subject.utf8)
        add(text.utf8)
        add((original?.text ?? "").utf8)
        return SHA256.digest(bytes)
    }
}

extension MessageStamp {
    /// The same ID and time always give the same bytes. The ID itself isn't in it, because everybody who gets
    /// the message sees this.
    init(for id: OperationID, at seconds: Int64, from sender: OutgoingMailbox) throws(MessageError) {
        func name(_ use: String) -> String { String(SHA256.hex(SHA256.digest(Array("photonmail \(use) \(id)".utf8))).prefix(32)) }
        let domain = String(decoding: sender.address.domain, as: UTF8.self)
        try self.init(
            secondsSinceEpoch: seconds, messageID: MessageID("<\(name("message"))@\(domain)>"),
            boundary: Self.boundaryPrefix + name("boundary"))
    }
}
