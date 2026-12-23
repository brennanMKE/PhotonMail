import HTTPCore

/// The identifier of a message (RFC 5322 section 3.6.4), such as `<1234@example.com>`.
///
/// It may come from a hostile message, so only ASCII letters, digits, dots and the punctuation of an
/// atom are allowed around one `@`, and brackets and colons after it. Dots may be anywhere, because
/// real identifiers have them in odd places. Quotes, comments and spaces are refused.
package struct MessageID: Sendable, Hashable, CustomStringConvertible {
    /// Longest identifier, in bytes with its angle brackets.
    package static let limit = 400

    /// The identifier with its angle brackets.
    package let description: String

    /// `text` must have its angle brackets.
    package init(_ text: String) throws(MessageError) {
        try TextCheck.check(text, as: .messageID, limit: Self.limit)
        guard Self.isValid(Array(text.utf8)[...]) else { throw .malformed(.messageID) }
        description = text
    }

    fileprivate init?(_ bytes: ArraySlice<UInt8>) {
        guard bytes.count <= Self.limit, Self.isValid(bytes) else { return nil }
        description = String(decoding: bytes, as: UTF8.self)
    }

    private static func isValid(_ bytes: ArraySlice<UInt8>) -> Bool {
        guard bytes.count >= 2, bytes.first == 0x3C, bytes.last == 0x3E else { return false }
        let halves = bytes.dropFirst().dropLast().split(separator: 0x40, omittingEmptySubsequences: false)
        guard halves.count == 2, !halves[0].isEmpty, !halves[1].isEmpty else { return false }
        return halves[0].allSatisfy(isAllowed)
            && halves[1].allSatisfy { isAllowed($0) || $0 == 0x5B || $0 == 0x5D || $0 == 0x3A }
    }

    private static func isAllowed(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2E: true
        // ! # $ % & ' * + - / = ? ^ _ ` { | } ~
        case 0x21, 0x23...0x27, 0x2A, 0x2B, 0x2D, 0x2F, 0x3D, 0x3F, 0x5E...0x60, 0x7B...0x7E: true
        default: false
        }
    }
}

/// What a reply needs to be shown in its thread (RFC 5322 section 3.6.4).
package struct ReplyThread: Sendable, Hashable {
    /// Most identifiers in `References`, counting the parent.
    package static let referenceLimit = 32

    /// The message replied to: the value of `In-Reply-To`.
    package let parent: MessageID
    /// The value of `References`: oldest first, and the parent last.
    package let references: [MessageID]
    /// Items left out of ``references``, because there were too many or they couldn't be read.
    package let omittedReferences: Int

    /// `ancestors` are the messages before `parent`, oldest first. If there are too many, the first
    /// and the most recent are kept.
    package init(parent: MessageID, ancestors: [MessageID] = []) {
        self.init(parent: parent, ancestors: ancestors, unreadable: 0)
    }

    private init(parent: MessageID, ancestors: [MessageID], unreadable: Int) {
        self.parent = parent
        let room = Self.referenceLimit - 1
        if ancestors.count > room {
            references = [ancestors[0]] + ancestors.suffix(room - 1) + [parent]
        } else {
            references = ancestors + [parent]
        }
        omittedReferences = unreadable + ancestors.count + 1 - references.count
    }

    /// Reads the thread from the header of the message replied to, which may be hostile.
    ///
    /// Throws if that message doesn't have exactly one `Message-ID` that can be written as it is. A
    /// reply can then only be sent outside the thread. Unreadable older references are counted in
    /// ``omittedReferences``.
    package init(replyingTo header: HeaderBlock) throws(MessageError) {
        let fields = header.fields(named: "Message-ID")
        guard let field = fields.first else { throw .empty(.messageID) }
        guard fields.count == 1, let parent = MessageID(Self.value(of: field, in: header)[...]) else { throw .malformed(.messageID) }

        var ancestors: [MessageID] = []
        var unreadable = 0
        let references = header.fields(named: "References")
        if references.count == 1 {
            (ancestors, unreadable) = Self.identifiers(in: Self.value(of: references[0], in: header))
        } else if references.count > 1 {
            unreadable = references.count
        } else {
            // Only a single identifier says which message came before.
            let replies = header.fields(named: "In-Reply-To")
            if replies.count == 1 {
                let found = Self.identifiers(in: Self.value(of: replies[0], in: header))
                if found.0.count == 1, found.unreadable == 0 { ancestors = found.0 }
            }
        }
        self.init(parent: parent, ancestors: ancestors, unreadable: unreadable)
    }

    private static func value(of field: HeaderBlock.Field, in header: HeaderBlock) -> [UInt8] {
        var value = ByteBuffer()
        header.appendValue(of: field, to: &value)
        return value.withReadableSpan { span in span.indices.map { span[$0] } }
    }

    /// Splits at white space, and between `>` and `<`, which some software writes without a space.
    private static func identifiers(in value: [UInt8]) -> ([MessageID], unreadable: Int) {
        var found: [MessageID] = []
        var unreadable = 0
        var start = 0
        func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 }
        while start < value.count {
            if isSpace(value[start]) {
                start += 1
                continue
            }
            var end = start + 1
            while end < value.count, !isSpace(value[end]), !(value[end] == 0x3C && value[end - 1] == 0x3E) { end += 1 }
            if let identifier = MessageID(value[start..<end]) { found.append(identifier) } else { unreadable += 1 }
            start = end
        }
        return (found, unreadable)
    }
}
