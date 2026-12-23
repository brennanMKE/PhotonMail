package import HTTPCore

/// What a message or part contains, from its `Content-Type` field (RFC 2045 section 5).
package struct ContentType: Sendable {
    /// What a missing or unreadable field means.
    package enum Default: Sendable, Equatable {
        /// `text/plain; charset=us-ascii`, everywhere but in a digest.
        case plainText
        /// `message/rfc822`, for the parts of a `multipart/digest` (RFC 2046 section 5.1.5).
        case message
    }

    /// The type and subtype in lower case, such as `text` and `plain`, in ``bytes``.
    package let type: ByteView
    package let subtype: ByteView
    package private(set) var parameters: MIMEParameters
    /// The field was missing or unreadable, so this is the default.
    package private(set) var isDefault = false

    /// What the views point into.
    package var bytes: ByteBuffer { parameters.bytes }
    /// The field is malformed or repeated, or repeats a parameter, so other software may read it
    /// differently.
    package var isDoubtful: Bool { parameters.isDoubtful }

    /// Reads the first `Content-Type` of `header`. An unreadable one loses its parameters too.
    package init(in header: HeaderBlock, default defaultType: Default = .plainText) {
        let source = SingleField(named: "Content-Type", in: header)
        if let field = source.field, let read = header.bytes.withSpan(of: field.rawValue, { Self($0) }) {
            self = read
        } else {
            self.init(defaultType)
            isDefault = true
            if source.field != nil { parameters.markDoubtful() }
        }
        if source.isDoubtful { parameters.markDoubtful() }
    }

    private init(_ defaultType: Default) {
        let field = switch defaultType {
        case .plainText: ByteBuffer("text/plain; charset=us-ascii")
        case .message: ByteBuffer("message/rfc822")
        }
        guard let parsed = field.withReadableSpan({ Self($0) }) else { preconditionFailure("the defaults are valid") }
        self = parsed
    }

    private init?(_ field: Span<UInt8>) {
        var scanner = MIMEScanner()
        scanner.skipSpace(in: field)
        let type = scanner.token(in: field)
        scanner.skipSpace(in: field)
        guard !type.isEmpty, scanner.position < field.count, field[scanner.position] == 0x2F else { return nil }
        scanner.position += 1
        scanner.skipSpace(in: field)
        let subtype = scanner.token(in: field)
        guard !subtype.isEmpty else { return nil }
        parameters = MIMEParameters(field, scanner: &scanner)
        self.type = parameters.storeLowercased(type, of: field)
        self.subtype = parameters.storeLowercased(subtype, of: field)
    }

    /// Whether this is `type/subtype`, or any subtype of `type` without one. Case doesn't matter.
    package func matches(_ type: StaticString, _ subtype: StaticString? = nil) -> Bool {
        guard self.type.equalsCaseInsensitive(type, in: bytes) else { return false }
        guard let subtype else { return true }
        return self.subtype.equalsCaseInsensitive(subtype, in: bytes)
    }

    /// The character set's name as written, in ``bytes``. Without one, text is US-ASCII.
    package var charset: ByteView? { parameters.first(named: "charset")?.value }

    /// The boundary between the parts of a multipart, in ``bytes``. Not checked against RFC 2046,
    /// which allows 1 to 70 characters.
    package var boundary: ByteView? { parameters.first(named: "boundary")?.value }
}

/// How to present a part, from its `Content-Disposition` field (RFC 2183).
package struct ContentDisposition: Sendable {
    package enum Kind: Sendable, Equatable {
        case inline
        /// Also any other or unreadable value (RFC 2183 section 2.8).
        case attachment
    }

    package let kind: Kind
    package private(set) var parameters: MIMEParameters
    /// The field is malformed or repeated, or repeats a parameter, so other software may read it
    /// differently.
    package var isDoubtful: Bool { parameters.isDoubtful }

    /// Reads the first `Content-Disposition` of `header`, or returns `nil` if there is none.
    package init?(in header: HeaderBlock) {
        let source = SingleField(named: "Content-Disposition", in: header)
        guard let field = source.field else { return nil }
        self = header.bytes.withSpan(of: field.rawValue) { Self($0) }
        if source.isDoubtful { parameters.markDoubtful() }
    }

    private init(_ field: Span<UInt8>) {
        var scanner = MIMEScanner()
        scanner.skipSpace(in: field)
        let start = scanner.position
        var kind = scanner.token(in: field)
        scanner.skipSpace(in: field)
        if kind.isEmpty || scanner.position < field.count && field[scanner.position] == 0x3D {
            // The kind is missing, as in `filename="a.txt"`. Keep the parameters.
            kind = start..<start
            scanner.position = start
            scanner.isDoubtful = true
        }
        parameters = MIMEParameters(field, scanner: &scanner)
        let name = parameters.storeLowercased(kind, of: field)
        self.kind = name.equals("inline", in: parameters.bytes) ? .inline : .attachment
    }
}

/// How a body is encoded, from its `Content-Transfer-Encoding` field (RFC 2045 section 6).
package struct ContentTransferEncoding: Sendable, Equatable {
    /// The decoder to use. A missing field means `7bit`, and so ``TransferDecoder/Encoding/identity``.
    package private(set) var decoding = TransferDecoder.Encoding.identity
    /// The encoding is unknown, such as `x-uuencode`. Its bytes pass through unchanged, and the
    /// part must be treated as `application/octet-stream` whatever its type says, because the bytes
    /// aren't what the type describes (RFC 2045 section 6.4).
    package private(set) var isUnknown = false
    /// The field is malformed or repeated, so other software may read it differently.
    package private(set) var isDoubtful = false

    /// Reads the first `Content-Transfer-Encoding` of `header`.
    package init(in header: HeaderBlock) {
        let source = SingleField(named: "Content-Transfer-Encoding", in: header)
        guard let field = source.field else { return }
        isDoubtful = source.isDoubtful
        header.bytes.withSpan(of: field.rawValue) { read($0) }
    }

    private mutating func read(_ field: Span<UInt8>) {
        var scanner = MIMEScanner()
        scanner.skipSpace(in: field)
        let range = scanner.token(in: field)
        scanner.skipSpace(in: field)
        // Something follows, usually a semicolon.
        if scanner.isDoubtful || scanner.position < field.count { isDoubtful = true }
        if range.isEmpty, scanner.position == field.count {
            isDoubtful = true   // an empty field says no more than a missing one
            return
        }

        var name = ByteBuffer()
        name.append(contentsOf: field.extracting(range))
        let view = name.readableView
        if view.equalsCaseInsensitive("base64", in: name) {
            decoding = .base64
        } else if view.equalsCaseInsensitive("quoted-printable", in: name) {
            decoding = .quotedPrintable
        } else if view.equalsCaseInsensitive("7bit", in: name) || view.equalsCaseInsensitive("8bit", in: name)
            || view.equalsCaseInsensitive("binary", in: name) {
            decoding = .identity
        } else {
            isUnknown = true
            isDoubtful = true
        }
    }
}

/// The first field of a name that may appear only once.
private struct SingleField {
    var field: HeaderBlock.Field?
    /// There are more, or this one has bytes or syntax that software reads differently.
    var isDoubtful = false

    init(named name: StaticString, in header: HeaderBlock) {
        let fields = header.fields(named: name)
        guard let first = fields.first else { return }
        field = first
        isDoubtful = fields.count > 1 || first.hasSpaceBeforeColon || first.hasNUL || first.hasBareCR || first.hasBareLF
    }
}
