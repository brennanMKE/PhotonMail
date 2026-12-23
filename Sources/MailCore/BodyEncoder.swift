import HTTPCore

/// Encodes base64 (RFC 2045 section 6.8) as a stream, holding at most two bytes. Lines have 76
/// characters, and the last has no CRLF.
struct Base64Encoder: Sendable {
    private static let lineLength = 76

    private var held: [UInt8] = []
    private var column = 0

    /// The exact number of characters for `count` bytes, with line ends.
    static func encodedSize(of count: Int) -> Int {
        guard count > 0 else { return 0 }
        let characters = (count + 2) / 3 * 4
        return characters + (characters - 1) / lineLength * 2
    }

    /// Most bytes that ``encode(_:into:)`` appends for `count` bytes. ``finish(into:)`` appends at
    /// most this for none.
    static func maximumOutput(for count: Int) -> Int {
        let characters = (count + 4) / 3 * 4
        return characters + (characters / lineLength + 1) * 2
    }

    mutating func encode(_ bytes: Span<UInt8>, into output: inout ByteBuffer) {
        output.withWriter(reservingCapacity: Self.maximumOutput(for: bytes.count)) { writer in
            for index in bytes.indices {
                held.append(bytes[index])
                if held.count == 3 { writeGroup(to: &writer) }
            }
        }
    }

    /// Appends what was held, with padding.
    mutating func finish(into output: inout ByteBuffer) {
        guard !held.isEmpty else { return }
        output.withWriter(reservingCapacity: Self.maximumOutput(for: 0)) { writeGroup(to: &$0) }
    }

    static func encode(_ bytes: [UInt8], into output: inout ByteBuffer) {
        var encoder = Base64Encoder()
        ByteBuffer(bytes: bytes).withReadableSpan { encoder.encode($0, into: &output) }
        encoder.finish(into: &output)
    }

    private mutating func writeGroup(to output: inout ByteBuffer.Writer) {
        if column == Self.lineLength {
            output.append(0x0D, 0x0A)
            column = 0
        }
        let second = held.count > 1 ? held[1] : 0
        let third = held.count > 2 ? held[2] : 0
        output.append(Self.character(held[0] >> 2), Self.character((held[0] & 0x03) << 4 | second >> 4))
        output.append(held.count > 1 ? Self.character((second & 0x0F) << 2 | third >> 6) : 0x3D,
                      held.count > 2 ? Self.character(third & 0x3F) : 0x3D)
        column += 4
        held.removeAll(keepingCapacity: true)
    }

    private static func character(_ value: UInt8) -> UInt8 {
        switch value {
        case 0..<26: value + 0x41
        case 26..<52: value - 26 + 0x61
        case 52..<62: value - 52 + 0x30
        case 62: 0x2B
        default: 0x2F
        }
    }
}

/// The text of a message, checked and encoded.
///
/// The encoding is chosen by this rule:
///
/// 1. `7bit` if the text is ASCII, no line is over 78 bytes, and nothing in it is known to be changed
///    on the way or to be mistaken for something else: a space or tab at the end of a line, a line
///    that starts with `From `, or `=_`, which starts every boundary.
/// 2. Otherwise `quoted-printable` or `base64`, whichever is shorter. Quoted-printable wins a tie.
struct EncodedText {
    enum Encoding: String {
        case sevenBit = "7bit"
        case quotedPrintable = "quoted-printable"
        case base64
    }

    private(set) var encoding: Encoding
    private(set) var body = ByteBuffer()
    /// See ``MessageWriter/textHasInvisibleCharacters``.
    private(set) var hasInvisibleCharacters = false

    init(_ text: String, limit: Int) throws(MessageError) {
        guard text.utf8.count <= limit else { throw .tooLong(.text, limit: limit) }
        for scalar in text.unicodeScalars where scalar != "\t" && scalar != "\r" && scalar != "\n" {
            if scalar == "\0" { throw .lineBreakOrNUL(.text) }
            if TextCheck.isControl(scalar) { throw .controlCharacter(.text) }
            if TextCheck.isInvisible(scalar) { hasInvisibleCharacters = true }
        }
        let lines = try Self.lines(of: text)

        if lines.allSatisfy(Self.isSafeAsItIs) {
            encoding = .sevenBit
            for line in lines {
                body.append(contentsOf: line)
                body.append("\r\n")
            }
            return
        }
        encoding = .quotedPrintable
        for line in lines { Self.appendQuotedPrintable(line, to: &body) }
        let size = lines.reduce(0) { $0 + $1.count + 2 }
        // Base64 of the whole text ends in a CRLF of its own, as the other encodings do.
        if Base64Encoder.encodedSize(of: size) + 2 < body.readableBytes {
            encoding = .base64
            var encoder = Base64Encoder()
            body = ByteBuffer()
            for line in lines {
                ByteBuffer(bytes: line + [0x0D, 0x0A]).withReadableSpan { encoder.encode($0, into: &body) }
            }
            encoder.finish(into: &body)
            body.append("\r\n")
        }
    }

    /// The lines without their ends. Text that ends with a line end has no empty line after it.
    private static func lines(of text: String) throws(MessageError) -> [ArraySlice<UInt8>] {
        let bytes = Array(text.utf8)
        var lines: [ArraySlice<UInt8>] = []
        var start = 0
        for index in bytes.indices {
            if bytes[index] == 0x0D {
                guard index + 1 < bytes.count, bytes[index + 1] == 0x0A else { throw .lineBreakOrNUL(.text) }
            } else if bytes[index] == 0x0A {
                lines.append(bytes[start..<(index > start && bytes[index - 1] == 0x0D ? index - 1 : index)])
                start = index + 1
            }
        }
        if start < bytes.count { lines.append(bytes[start...]) }
        return lines
    }

    private static func isSafeAsItIs(_ line: ArraySlice<UInt8>) -> Bool {
        guard line.count <= HeaderWriter.lineLength, line.last != 0x20, line.last != 0x09, !startsWithFrom(line) else { return false }
        var previous: UInt8 = 0
        for byte in line {
            if byte >= 0x80 || previous == 0x3D && byte == 0x5F { return false }
            previous = byte
        }
        return true
    }

    /// Mail stored in mbox files gets a `>` in front of such a line.
    private static func startsWithFrom(_ line: ArraySlice<UInt8>) -> Bool { line.starts(with: "From ".utf8) }

    /// RFC 2045 section 6.7, with lines of at most 76 characters.
    private static func appendQuotedPrintable(_ line: ArraySlice<UInt8>, to output: inout ByteBuffer) {
        let digits = Array("0123456789ABCDEF".utf8)
        var column = 0
        for index in line.indices {
            let byte = line[index]
            let isLast = index == line.endIndex - 1
            func canStay(atStart: Bool) -> Bool {
                switch byte {
                case 0x20, 0x09: !isLast
                case 0x3D: false
                case 0x46 where atStart: !startsWithFrom(line[index...])
                default: byte > 0x20 && byte < 0x7F
                }
            }
            var isLiteral = canStay(atStart: column == 0)
            // A line that goes on needs room for the `=` of a soft break.
            if column + (isLiteral ? 1 : 3) > (isLast ? 76 : 75) {
                output.append("=\r\n")
                column = 0
                isLiteral = canStay(atStart: true)
            }
            if isLiteral {
                output.append(byte)
                column += 1
            } else {
                output.append(0x3D)
                output.append(digits[Int(byte >> 4)])
                output.append(digits[Int(byte & 15)])
                column += 3
            }
        }
        output.append("\r\n")
    }
}
