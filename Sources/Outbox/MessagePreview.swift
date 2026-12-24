import HTTPCore
package import MailCore
import Policy

/// What the owner is shown before approving, read from the bytes that would be sent.
///
/// The words are an agent's. **Whoever shows them must make hidden characters visible,** for example with
/// `QuotedText`, and show every address, warning and attachment. Printing a preview shows none of it,
/// because messages don't belong in a log.
package struct MessagePreview: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    package struct Person: Sendable, Equatable {
        /// The name as recipients see it. The agent chose it, so always show the address too.
        package let name: String?
        package let address: EmailAddress
    }

    package struct Attachment: Sendable, Equatable {
        package let name: String
        package let type: String
        /// Bytes after decoding.
        package let byteCount: Int
    }

    package enum Warning: Sendable, Equatable {
        /// The message has a `Reply-To`, so answers to it go to these addresses and not to its sender. Our
        /// writer never makes one.
        case answersGoTo([EmailAddress])
        /// This is a reply, and these recipients aren't its sender: only a `Reply-To` names them, or nothing
        /// in the message replied to does.
        case replyGoesTo([EmailAddress])
        /// This is a reply, but who wrote the message replied to couldn't be read for certain.
        case replyIsUncertain
        /// The text has direction marks or other characters that can't be seen.
        case hiddenCharacters
    }

    package let from: Person
    package let to: [Person]
    package let cc: [Person]
    /// Everybody else who gets it. The other recipients don't see them.
    package let bcc: [EmailAddress]
    package let subject: String
    package let text: String
    package let attachments: [Attachment]
    package let warnings: [Warning]

    package var description: String { "MessagePreview(hidden)" }
    package var debugDescription: String { description }
    package var customMirror: Mirror { Mirror(self, children: []) }

    /// Reads `message` as a recipient's software would. Refuses it as ``OutboxRefusal/unreadable`` if anything
    /// in it is in doubt or doesn't fit the envelope, because then the owner would see something else than
    /// the recipients get.
    init(_ message: FinalMessage, composition: Composition, hasHiddenCharacters: Bool) async throws(OutboxRefusal) {
        var parser = MIMEParser()
        var summary = MessageSummary(textLimit: message.bytes.readableBytes)
        var header: HeaderBlock?
        do throws(MIMEParserError) {
            for piece in FinalMessage.pieces(of: message.bytes) {
                var taken = 0
                while taken < piece.length {
                    let rest = ByteView(offset: piece.offset + taken, length: piece.length - taken)
                    taken += message.bytes.withSpan(of: rest) { parser.append($0) }
                    try Self.read(&parser, into: &summary, header: &header)
                }
                await Task.yield()
            }
            parser.finish()
            try Self.read(&parser, into: &summary, header: &header)
        } catch { throw .unreadable }

        guard let header, parser.issues.isEmpty, header.fields.allSatisfy({ !$0.isMalformed && !$0.hasSpaceBeforeColon }),
              header.fields(named: "Bcc").isEmpty, header.fields(named: "Sender").isEmpty,
              header.fields(named: "Subject").count == 1
        else { throw .unreadable }

        let from = try Self.people("From", in: header)
        guard from.count == 1, from[0].address == message.sender else { throw .unreadable }
        let to = try Self.people("To", in: header), cc = try Self.people("Cc", in: header)
        let shown = (to + cc).map(\.address)
        guard message.recipients.starts(with: shown) else { throw .unreadable }

        guard summary.texts.count == 1, summary.otherVersions.isEmpty,
              !summary.texts[0].isHTML, !summary.texts[0].isTruncated, !summary.texts[0].isGuessed, !summary.texts[0].item.isDamaged
        else { throw .unreadable }
        let text = summary.texts[0].utf8
        var attachments: [Attachment] = []
        for item in summary.attachments {
            guard let name = item.name, !item.isDamaged else { throw .unreadable }
            attachments.append(Attachment(name: name, type: item.type, byteCount: item.size))
        }

        self.from = from[0]
        self.to = to
        self.cc = cc
        bcc = Array(message.recipients.dropFirst(shown.count))
        subject = header.decodedText(of: header.fields(named: "Subject")[0])
        self.text = text.readableView.string(in: text)
        self.attachments = attachments

        var warnings: [Warning] = []
        let answers = try Self.people("Reply-To", in: header).map(\.address)
        if answers.contains(where: { $0 != message.sender }) { warnings.append(.answersGoTo(answers)) }
        warnings += Self.warnings(message.recipients, composition)
        if hasHiddenCharacters { warnings.append(.hiddenCharacters) }
        self.warnings = warnings
    }

    private static func read(
        _ parser: inout MIMEParser, into summary: inout MessageSummary, header: inout HeaderBlock?
    ) throws(MIMEParserError) {
        while let event = try parser.next() {
            if case .partStarted(let part) = event, part.index == 0 { header = part.header }
            summary.add(event, from: parser.buffer)
        }
    }

    private static func people(_ name: StaticString, in header: HeaderBlock) throws(OutboxRefusal) -> [Person] {
        let fields = header.fields(named: name)
        guard fields.count <= 1 else { throw .unreadable }
        guard let field = fields.first else { return [] }
        let list = AddressList(parsing: field, in: header)
        guard list.doubts.isEmpty else { throw .unreadable }
        return list.mailboxes.map { mailbox in
            // Decoded only now, after the address was read.
            let shown = mailbox.name.map { name in
                var text = ByteBuffer()
                ByteBuffer(bytes: name).withReadableSpan { _ = EncodedWords.decode($0, into: &text) }
                return text.readableView.string(in: text)
            }
            return Person(name: shown, address: mailbox.address)
        }
    }

    private static func warnings(_ recipients: [EmailAddress], _ composition: Composition) -> [Warning] {
        guard case .reply(let found, let replyTo) = composition else { return [] }
        guard let message = found, let from = message.from.addresses, let to = message.to.addresses,
              let cc = message.cc.addresses, let answers = replyTo.addresses
        else { return [.replyIsUncertain] }
        // As the ledger compares them.
        func keys(_ addresses: [EmailAddress]) -> Set<String> { Set(addresses.map { $0.description.lowercased() }) }
        let writers = keys(from), others = keys(to + cc), redirected = keys(answers)
        let elsewhere = recipients.filter { recipient in
            let key = recipient.description.lowercased()
            return !writers.contains(key) && (redirected.contains(key) || !others.contains(key))
        }
        return elsewhere.isEmpty ? [] : [.replyGoesTo(elsewhere)]
    }
}
