/// The most a ``MIMEParser`` accepts.
package struct MIMELimits: Sendable, Equatable {
    /// Levels of parts below the message itself. A multipart or attached message at the last level
    /// isn't opened: its body is passed on as bytes, with ``MIMEIssues/tooDeep``.
    package var nesting: Int
    /// Parts in the whole message, counting the message itself, multiparts and attached messages.
    /// One more is an error.
    package var parts: Int
    /// Longest header line in bytes, not counting its CRLF. A longer one is an error. The parser's
    /// buffer is about twice this size. Body lines have no limit.
    package var headerLineLength: Int
    /// The header of each part. Going over it is an error.
    package var header: HeaderLimits

    package init(nesting: Int = 20, parts: Int = 1000, headerLineLength: Int = 64 * 1024, header: HeaderLimits = HeaderLimits()) {
        precondition(nesting >= 0 && parts > 0 && headerLineLength > 0 && headerLineLength <= 1 << 30, "MIME limits out of range")
        self.nesting = nesting
        self.parts = parts
        self.headerLineLength = headerLineLength
        self.header = header
    }
}

/// The message went over a limit and can't be read further.
package enum MIMEParserError: Error, Sendable, Equatable {
    case tooManyParts(limit: Int)
    case headerLineTooLong(limit: Int)
    case header(HeaderError)
}

/// What is unusual about a part. Other software may show such a message differently, which can be
/// used to hide something from one reader. Some of these also occur in honest mail.
package struct MIMEIssues: OptionSet, Sendable, Hashable {
    package let rawValue: UInt32
    package init(rawValue: UInt32) { self.rawValue = rawValue }

    // Known when the part starts.

    /// `Content-Type`, `Content-Disposition` or `Content-Transfer-Encoding` is malformed or repeated.
    package static let doubtfulHeader = Self(rawValue: 1 << 0)
    /// The header has a line that isn't a field, a space before a colon, a NUL, or a CR or LF that
    /// isn't part of a CRLF.
    package static let malformedHeader = Self(rawValue: 1 << 1)
    /// A multipart whose boundary is missing, empty, over ``MIMEParser/boundaryLimit`` or has a line
    /// ending in it. It isn't opened.
    package static let unusableBoundary = Self(rawValue: 1 << 2)
    /// The boundary breaks RFC 2046, is written with RFC 2231, or can be confused with that of an
    /// enclosing multipart.
    package static let doubtfulBoundary = Self(rawValue: 1 << 3)
    /// A multipart or attached message claims to be encoded, which RFC 2045 forbids. The multipart
    /// is opened as if it weren't; the message isn't opened.
    package static let encodedContainer = Self(rawValue: 1 << 4)
    /// The transfer encoding is unknown, so the part is `application/octet-stream` and isn't opened.
    package static let unknownEncoding = Self(rawValue: 1 << 5)
    /// A multipart or attached message below ``MIMELimits/nesting``. It isn't opened.
    package static let tooDeep = Self(rawValue: 1 << 6)

    // Known when the part ends.

    /// Something here that isn't a boundary line can be taken for one: more text follows the
    /// boundary, or it follows a CR or LF that isn't part of a CRLF. It was passed on as content.
    package static let hiddenBoundary = Self(rawValue: 1 << 7)
    /// A multipart's boundary appears again after its final one. It was not taken as a boundary.
    package static let boundaryAfterEnd = Self(rawValue: 1 << 8)
    /// A multipart without its final boundary. The message may be cut off.
    package static let missingEnd = Self(rawValue: 1 << 9)
    /// A multipart without a single part.
    package static let noParts = Self(rawValue: 1 << 10)
    /// Text before the first part of a multipart, which isn't shown. Often harmless, such as "This
    /// is a multi-part message in MIME format".
    package static let textBeforeParts = Self(rawValue: 1 << 11)
    /// Text after the final boundary of a multipart, which isn't shown.
    package static let textAfterParts = Self(rawValue: 1 << 12)
}

/// A part of a message, or the message itself, as known from its header.
package struct MIMEPart: Sendable {
    package enum Content: Sendable, Equatable {
        /// Its body follows as bytes.
        case bytes
        /// Its parts follow.
        case parts
        /// An attached message, which follows as this part's only child, unless the body is empty.
        case message
    }

    /// The position among all parts, in the order they start. The message itself is 0.
    package let index: Int
    /// The number of parts around this one.
    package let depth: Int
    package let header: HeaderBlock
    /// The type the header states. Check ``isUntyped`` before relying on it.
    package let type: ContentType
    package let disposition: ContentDisposition?
    package let encoding: ContentTransferEncoding
    package let content: Content
    /// What is known so far. ``MIMEPartEnd/issues`` has all of them.
    package let issues: MIMEIssues
    /// Where the body starts, as an offset in the message.
    package let bodyOffset: Int

    /// The part must be treated as `application/octet-stream` whatever its type says.
    package var isUntyped: Bool { encoding.isUnknown }
}

/// The end of a part.
package struct MIMEPartEnd: Sendable, Equatable {
    package let index: Int
    package let depth: Int
    /// Bytes in the body as sent, still encoded. The body of a multipart or attached message
    /// includes everything in it. The line ending before a boundary isn't counted.
    package let bodySize: Int
    package let issues: MIMEIssues
}
