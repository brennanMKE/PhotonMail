import HTTPCore

/// A message to send or to save as a draft. ``MessageWriter`` turns it into bytes.
///
/// There is one `From`, and no way to give a header line, a `Reply-To` or a `Sender`. The types it is
/// made of check their own values, so one that exists is safe to write.
package struct OutgoingMessage: Sendable, Equatable {
    package var from: OutgoingMailbox
    package var to: [OutgoingMailbox]
    package var cc: [OutgoingMailbox]
    /// Only for the envelope. Never written to the message.
    package var bcc: [OutgoingMailbox]
    package var subject: String
    /// Plain text. LF and CRLF both end a line. If the last line has no ending, one is added.
    package var text: String
    package var attachments: [OutgoingAttachment]
    /// Set when this is a reply.
    package var thread: ReplyThread?

    package init(
        from: OutgoingMailbox, to: [OutgoingMailbox] = [], cc: [OutgoingMailbox] = [], bcc: [OutgoingMailbox] = [],
        subject: String, text: String, attachments: [OutgoingAttachment] = [], thread: ReplyThread? = nil
    ) {
        self.from = from
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.subject = subject
        self.text = text
        self.attachments = attachments
        self.thread = thread
    }
}

/// Why a message can't be written. Holds no text from the message, so it can be logged.
package enum MessageError: Error, Sendable, Equatable {
    package enum Part: Sendable, Equatable {
        case address, name, subject, text, attachmentName, attachmentType, attachmentSize, messageID, boundary
        /// A finished header field. The parts are checked first, so this is never expected.
        case header
    }

    /// CR, LF or NUL. In the text, a CR without an LF, or NUL.
    case lineBreakOrNUL(Part)
    /// Another control character, or a Unicode line or paragraph separator.
    case controlCharacter(Part)
    /// A direction mark or another character that can't be seen.
    case invisibleCharacter(Part)
    case malformed(Part)
    case empty(Part)
    case tooLong(Part, limit: Int)
    /// The display name has an `@` and isn't the mailbox's own address.
    case nameLooksLikeAddress
    /// The display name has an encoded word, so mail software would show something else. Decode a
    /// name from a received message before using it.
    case nameIsEncoded
    /// `message` and `multipart` can't be sent in base64 (RFC 2046 section 5).
    case unsupportedAttachmentType
    case noRecipients
    case tooManyRecipients(limit: Int)
    /// Two recipients have the same address. The index counts through To, Cc and Bcc.
    case duplicateRecipient(index: Int)
    case tooManyAttachments(limit: Int)
    case dateOutOfRange
    case messageTooLarge(limit: Int)
    /// An attachment had more or fewer bytes than it declared.
    case attachmentSizeMismatch(index: Int)
    /// The writer's functions were called in the wrong order, or after an error.
    case wrongOrder
}

/// An address for a message to be sent, with the name shown beside it.
package struct OutgoingMailbox: Sendable, Hashable {
    /// Longest display name, in bytes of UTF-8.
    package static let nameLimit = 256

    package let name: String?
    package let address: EmailAddress

    /// `address` must be a bare address such as `ann@example.com`: no name, comment or spaces, and
    /// nothing that ``AddressList`` has doubts about, such as a local part that needs quotes.
    package init(name: String? = nil, address: String) throws(MessageError) {
        try TextCheck.check(address, as: .address)
        let list = ByteBuffer(bytes: address.utf8).withReadableSpan { AddressList(parsing: $0) }
        guard list.doubts.isEmpty, list.items.count == 1, case .mailbox(let mailbox) = list.items[0], mailbox.name == nil,
              Self.isWhole(mailbox.address, of: address) else { throw .malformed(.address) }
        self.address = mailbox.address
        self.name = name
        if let name { try Self.check(name, for: mailbox.address) }
    }

    /// Checks `address` again, because one read from a message may have come with doubts.
    package init(name: String? = nil, address: EmailAddress) throws(MessageError) {
        try self.init(name: name, address: address.description)
        // An address that isn't UTF-8 changes when it becomes text.
        guard self.address == address else { throw .malformed(.address) }
    }

    /// The address isn't ASCII, so sending needs SMTPUTF8 (RFC 6531).
    package var needsSMTPUTF8: Bool { !(address.localPart + address.domain).allSatisfy { $0 < 0x80 } }

    /// The parser drops comments, spaces, brackets and unneeded quotes, and those are refused here.
    /// Only the case of the domain may differ.
    private static func isWhole(_ address: EmailAddress, of text: String) -> Bool {
        let bytes = Array(text.utf8)
        let start = address.localPart.count + 1
        return bytes.count == start + address.domain.count
            && bytes.prefix(start).elementsEqual(address.localPart + [0x40])
            && bytes.dropFirst(start).map(ASCII.lowercased) == address.domain
    }

    private static func check(_ name: String, for address: EmailAddress) throws(MessageError) {
        try TextCheck.check(name, as: .name, limit: nameLimit)
        guard !name.unicodeScalars.allSatisfy(\.properties.isWhitespace) else { throw .empty(.name) }
        // Also the characters that become `@` in compatibility normalization.
        let hasAt = name.unicodeScalars.contains { $0 == "@" || $0 == "\u{FE6B}" || $0 == "\u{FF20}" }
        if hasAt, name.lowercased() != address.description.lowercased() { throw .nameLooksLikeAddress }
        var decoded = ByteBuffer()
        ByteBuffer(bytes: name.utf8).withReadableSpan { _ = EncodedWords.decode($0, into: &decoded) }
        guard decoded.readableView.string(in: decoded).utf8.elementsEqual(name.utf8) else { throw .nameIsEncoded }
    }
}

/// An attachment without its content, which is given to ``MessageWriter`` in chunks.
package struct OutgoingAttachment: Sendable, Hashable {
    /// Longest type and longest subtype (RFC 6838 section 4.2).
    package static let typeLimit = 127

    package let name: String
    /// Type and subtype without parameters, such as `application/pdf`.
    package let type: String
    /// The exact size of the content.
    package let byteCount: Int

    /// `name` must be one that ``AttachmentName/safeName(for:)`` leaves unchanged, so the owner
    /// approves the same name that the recipient saves.
    package init(name: String, type: String, byteCount: Int) throws(MessageError) {
        guard !name.isEmpty else { throw .empty(.attachmentName) }
        try TextCheck.check(name, as: .attachmentName, limit: AttachmentName.maximumLength)
        guard AttachmentName.safeName(for: name).utf8.elementsEqual(name.utf8) else { throw .malformed(.attachmentName) }

        try TextCheck.check(type, as: .attachmentType)
        let halves = type.utf8.split(separator: 0x2F, omittingEmptySubsequences: false)
        guard halves.count == 2, halves.allSatisfy({ !$0.isEmpty && $0.allSatisfy(ASCII.isTokenCharacter) }) else {
            throw .malformed(.attachmentType)
        }
        guard halves.allSatisfy({ $0.count <= Self.typeLimit }) else { throw .tooLong(.attachmentType, limit: Self.typeLimit) }
        let main = halves[0].map(ASCII.lowercased)
        guard main != Array("message".utf8), main != Array("multipart".utf8) else { throw .unsupportedAttachmentType }

        guard byteCount >= 0 else { throw .malformed(.attachmentSize) }
        self.name = name
        self.type = type
        self.byteCount = byteCount
    }
}

/// What makes a message unique. It is given rather than made up here, so that the same input gives the
/// same bytes: an approval is tied to their hash.
package struct MessageStamp: Sendable, Hashable {
    /// Every boundary starts with this. ``MessageWriter`` never writes it inside a part.
    package static let boundaryPrefix = "=_"
    /// Longest boundary (RFC 2046 section 5.1.1).
    package static let boundaryLimit = 70

    package let secondsSinceEpoch: Int64
    package let messageID: MessageID
    package let boundary: String

    /// `boundary` is `=_` and then 1 to 68 ASCII letters, digits, `-`, `.` or `_`. The date is
    /// written in UTC, so it doesn't tell where the sender is.
    package init(secondsSinceEpoch: Int64, messageID: MessageID, boundary: String) throws(MessageError) {
        guard (0...IMFFixdate.maximumSeconds).contains(secondsSinceEpoch) else { throw .dateOutOfRange }
        try TextCheck.check(boundary, as: .boundary, limit: Self.boundaryLimit)
        let rest = boundary.utf8.dropFirst(2)
        guard boundary.utf8.starts(with: Self.boundaryPrefix.utf8), !rest.isEmpty, rest.allSatisfy({ byte in
            switch byte {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x2E, 0x5F: true
            default: false
            }
        }) else { throw .malformed(.boundary) }
        self.secondsSinceEpoch = secondsSinceEpoch
        self.messageID = messageID
        self.boundary = boundary
    }
}

/// Characters that may not be in a header value.
enum TextCheck {
    static func check(_ text: String, as part: MessageError.Part, limit: Int = .max) throws(MessageError) {
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\r", "\n", "\0": throw .lineBreakOrNUL(part)
            case _ where isControl(scalar): throw .controlCharacter(part)
            case _ where isInvisible(scalar): throw .invisibleCharacter(part)
            default: break
            }
        }
        guard text.utf8.count <= limit else { throw .tooLong(part, limit: limit) }
    }

    static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.isASCII { return scalar.value < 0x20 || scalar.value == 0x7F }
        switch scalar.properties.generalCategory {
        case .control, .lineSeparator, .paragraphSeparator: return true
        default: return false
        }
    }

    /// Direction marks, zero-width spaces, tags and the like. The joiners and the two variation
    /// selectors that ordinary text and emoji need are not counted.
    static func isInvisible(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.isASCII { return false }
        switch scalar {
        case "\u{200C}", "\u{200D}", "\u{FE0E}", "\u{FE0F}": return false
        default: return scalar.properties.generalCategory == .format || scalar.properties.isDefaultIgnorableCodePoint
        }
    }
}
