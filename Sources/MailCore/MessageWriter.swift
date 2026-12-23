package import HTTPCore

/// Turns an ``OutgoingMessage`` into the bytes of a message (RFC 5322 and MIME).
///
/// ```
/// var writer = try MessageWriter(message, stamp: stamp)
/// var step = try writer.start(into: &output)
/// while case .attachment(let index) = step {
///     for chunk in chunks(of: index) { try writer.write(chunk, into: &output) }
///     step = try writer.endAttachment(into: &output)
/// }
/// ```
///
/// Everything but the content of attachments is checked before the first byte is written, and
/// ``size`` is exact. The same message, stamp and content always give the same bytes.
///
/// **Boundaries.** A boundary can't occur inside a part, whatever the content. It starts with `=_`,
/// and no part has those two characters together: base64 has `=` only at its end, quoted-printable
/// only before a hex digit or a line end, text with `=_` is never sent as `7bit`, and in the parts'
/// own headers file names have their `=` percent-encoded and types can't have one.
///
/// **Lines** have at most 78 bytes, except where an address or an identifier alone is longer. Those
/// have limits well below the 998 bytes that RFC 5322 allows.
package struct MessageWriter: Sendable {
    package struct Limits: Sendable, Equatable {
        /// Recipients in To, Cc and Bcc together.
        package var recipients: Int
        /// Bytes of UTF-8 in the subject.
        package var subjectBytes: Int
        /// Bytes in the message's own header, with the empty line after it. The default is what
        /// ``AddressList`` reads by default.
        package var headerBytes: Int
        /// Bytes of UTF-8 in the text, which is held in memory.
        package var textBytes: Int
        package var attachments: Int
        /// Bytes in the whole message as written. Providers have their own limit.
        package var messageBytes: Int

        package init(
            recipients: Int = 500, subjectBytes: Int = 1000, headerBytes: Int = 64 * 1024,
            textBytes: Int = 1024 * 1024, attachments: Int = 100, messageBytes: Int = 25 * 1024 * 1024
        ) {
            self.recipients = recipients
            self.subjectBytes = subjectBytes
            self.headerBytes = headerBytes
            self.textBytes = textBytes
            self.attachments = attachments
            self.messageBytes = messageBytes
        }
    }

    /// What the writer needs next.
    package enum Step: Sendable, Equatable {
        /// The content of the attachment with this index.
        case attachment(Int)
        /// Nothing: the message is complete.
        case finished
    }

    private enum State: Sendable {
        case ready
        case attachment(index: Int, remaining: Int)
        /// Complete, or failed.
        case ended
    }

    /// The sender for the envelope (SMTP `MAIL FROM`).
    package let envelopeSender: EmailAddress
    /// Every recipient for the envelope (SMTP `RCPT TO`): To, Cc and then Bcc.
    package let envelopeRecipients: [EmailAddress]
    /// The exact number of bytes in the finished message.
    package let size: Int
    /// An address isn't ASCII, so the message can only go to a server with SMTPUTF8 (RFC 6531).
    /// Without it the send must fail: nothing is converted here.
    package let needsSMTPUTF8: Bool
    /// The text has direction marks or other characters that can't be seen. They are ordinary in
    /// some languages, so they are sent, but whoever approves the message must be told.
    package let textHasInvisibleCharacters: Bool

    /// The header and the text, or everything if there are no attachments.
    private let head: ByteBuffer
    /// For each attachment, the boundary before it and its header.
    private let partHeads: [ByteBuffer]
    private let tail: ByteBuffer
    private let contentSizes: [Int]
    private var encoder = Base64Encoder()
    private var state = State.ready

    package init(_ message: OutgoingMessage, stamp: MessageStamp, limits: Limits = Limits()) throws(MessageError) {
        let recipients = message.to + message.cc + message.bcc
        guard !recipients.isEmpty else { throw .noRecipients }
        guard recipients.count <= limits.recipients else { throw .tooManyRecipients(limit: limits.recipients) }
        guard message.attachments.count <= limits.attachments else { throw .tooManyAttachments(limit: limits.attachments) }
        try Self.checkDuplicates(recipients)
        try TextCheck.check(message.subject, as: .subject, limit: limits.subjectBytes)
        let text = try EncodedText(message.text, limit: limits.textBytes)

        var header = HeaderWriter()
        try header.date(stamp.secondsSinceEpoch)
        try header.mailboxes("From", [message.from])
        try header.mailboxes("To", message.to)
        try header.mailboxes("Cc", message.cc)
        try header.subject(message.subject)
        try header.field("Message-ID", [stamp.messageID.description])
        if let thread = message.thread {
            try header.field("In-Reply-To", [thread.parent.description])
            try header.field("References", thread.references.map(\.description))
        }
        try header.field("MIME-Version", ["1.0"])
        if !message.attachments.isEmpty {
            try header.field("Content-Type", ["multipart/mixed;", "boundary=\"\(stamp.boundary)\""])
            header.endLine()
        }

        var textHeader = HeaderWriter()
        try textHeader.field("Content-Type", ["text/plain;", "charset=utf-8"])
        try textHeader.field("Content-Transfer-Encoding", [text.encoding.rawValue])
        textHeader.endLine()

        let headerSize = header.bytes.readableBytes + (message.attachments.isEmpty ? textHeader.bytes.readableBytes : 0)
        guard headerSize <= limits.headerBytes else { throw .tooLong(.header, limit: limits.headerBytes) }

        var head = header.bytes
        var partHeads: [ByteBuffer] = []
        var tail = ByteBuffer()
        if !message.attachments.isEmpty {
            head.append(contentsOf: "--\(stamp.boundary)\r\n".utf8)
            for attachment in message.attachments {
                var part = HeaderWriter()
                try part.field("Content-Type", [attachment.type])
                try part.field("Content-Transfer-Encoding", ["base64"])
                try part.attachmentDisposition(name: attachment.name)
                part.endLine()
                var bytes = ByteBuffer(bytes: "\r\n--\(stamp.boundary)\r\n".utf8)
                bytes.append(part.bytes)
                partHeads.append(bytes)
            }
            tail.append(contentsOf: "\r\n--\(stamp.boundary)--\r\n".utf8)
        }
        head.append(textHeader.bytes)
        head.append(text.body)

        var size = head.readableBytes + tail.readableBytes
        for (attachment, partHead) in zip(message.attachments, partHeads) {
            // Compared before encoding, so the sum can't overflow.
            guard attachment.byteCount <= limits.messageBytes, limits.messageBytes < Int.max / 4 else {
                throw .messageTooLarge(limit: limits.messageBytes)
            }
            size += partHead.readableBytes + Base64Encoder.encodedSize(of: attachment.byteCount)
            guard size <= limits.messageBytes else { throw .messageTooLarge(limit: limits.messageBytes) }
        }
        guard size <= limits.messageBytes else { throw .messageTooLarge(limit: limits.messageBytes) }

        envelopeSender = message.from.address
        envelopeRecipients = recipients.map(\.address)
        needsSMTPUTF8 = message.from.needsSMTPUTF8 || recipients.contains(where: \.needsSMTPUTF8)
        textHasInvisibleCharacters = text.hasInvisibleCharacters
        contentSizes = message.attachments.map(\.byteCount)
        self.size = size
        self.head = head
        self.partHeads = partHeads
        self.tail = tail
    }

    /// Addresses that differ only in case are almost always one mailbox, so they count as the same.
    /// Strings also compare equal when only their Unicode normalization differs.
    private static func checkDuplicates(_ recipients: [OutgoingMailbox]) throws(MessageError) {
        var seen: Set<String> = []
        for (index, recipient) in recipients.enumerated() {
            guard seen.insert(recipient.address.description.lowercased()).inserted else { throw .duplicateRecipient(index: index) }
        }
    }

    // MARK: Writing

    /// Most bytes that ``write(_:into:)`` appends for a chunk of `count` bytes. The writer itself
    /// holds at most two.
    package static func maximumOutput(for count: Int) -> Int { Base64Encoder.maximumOutput(for: count) }

    /// Appends everything before the first attachment's content.
    package mutating func start(into output: inout ByteBuffer) throws(MessageError) -> Step {
        guard case .ready = state else { throw fail(.wrongOrder) }
        output.append(head)
        return next(0, into: &output)
    }

    /// Appends a chunk of the current attachment's content. Nothing is appended if it throws.
    package mutating func write(_ chunk: Span<UInt8>, into output: inout ByteBuffer) throws(MessageError) {
        guard case .attachment(let index, let remaining) = state else { throw fail(.wrongOrder) }
        guard chunk.count <= remaining else { throw fail(.attachmentSizeMismatch(index: index)) }
        encoder.encode(chunk, into: &output)
        state = .attachment(index: index, remaining: remaining - chunk.count)
    }

    /// Ends the current attachment's content and appends everything up to the next one's.
    package mutating func endAttachment(into output: inout ByteBuffer) throws(MessageError) -> Step {
        guard case .attachment(let index, let remaining) = state else { throw fail(.wrongOrder) }
        guard remaining == 0 else { throw fail(.attachmentSizeMismatch(index: index)) }
        encoder.finish(into: &output)
        return next(index + 1, into: &output)
    }

    private mutating func next(_ index: Int, into output: inout ByteBuffer) -> Step {
        guard index < partHeads.count else {
            output.append(tail)
            state = .ended
            return .finished
        }
        output.append(partHeads[index])
        encoder = Base64Encoder()
        state = .attachment(index: index, remaining: contentSizes[index])
        return .attachment(index)
    }

    /// After an error the output is incomplete, so nothing more may be written.
    private mutating func fail(_ error: MessageError) -> MessageError {
        state = .ended
        return error
    }
}
