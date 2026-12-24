package import HTTPCore

/// A JSON value to send. It can only be written as valid JSON (RFC 8259): the parts are typed, keys
/// come from the code, and every text is escaped.
package indirect enum JSONOutput: Sendable {
    /// In this order. Don't use a key twice.
    case object([Member])
    case array([JSONOutput])
    case string(String)
    case integer(Int64)
    case boolean(Bool)
    case null
    /// A string with these bytes as base64.
    case base64(ByteBuffer)
    /// A string that holds another JSON text.
    case encoded(JSONOutput)

    package struct Member: Sendable {
        let key: StaticString
        let value: JSONOutput

        package init(_ key: StaticString, _ value: JSONOutput) {
            self.key = key
            self.value = value
        }
    }

    /// The whole text. Use ``JSONPieces`` for something that can be long.
    package var bytes: ByteBuffer {
        var pieces = JSONPieces(self)
        var bytes = ByteBuffer()
        while let piece = pieces.next() { bytes.append(piece) }
        return bytes
    }
}

extension JSONOutput: ExpressibleByDictionaryLiteral, ExpressibleByArrayLiteral, ExpressibleByStringLiteral {
    package init(dictionaryLiteral elements: (StaticString, JSONOutput)...) { self = .object(elements.map { Member($0.0, $0.1) }) }
    package init(arrayLiteral elements: JSONOutput...) { self = .array(elements) }
    package init(stringLiteral value: String) { self = .string(value) }
}

/// Writes a value piece by piece, so that a long one doesn't keep a thread from other work and isn't in
/// memory twice.
///
/// Besides what JSON asks for, it escapes characters that can't be seen or that change the direction of
/// text. The value stays the same, and looking at the raw text is safe. There are no line breaks, so a
/// text fits in one line of an event stream.
package struct JSONPieces: Sendable {
    /// About how long a piece is, in bytes. Escaping can make it up to six times as long, and another
    /// JSON text inside twice as long again.
    package static let pieceSize = 16 * 1024

    private enum Step: Sendable {
        case value(JSONOutput)
        case bytes(StaticString)
        /// The rest of a string, from this place on, and its closing quote.
        case text(String, String.Index)
        case base64(ByteBuffer, Int)
        indirect case encoded(JSONPieces)
    }

    /// What is left, with the next one last.
    private var steps: [Step]

    package init(_ value: JSONOutput) { steps = [.value(value)] }

    /// `nil` after the last piece. A piece is never empty.
    package mutating func next() -> ByteBuffer? {
        guard !steps.isEmpty else { return nil }
        var output: [UInt8] = []
        output.reserveCapacity(Self.pieceSize + 256)
        while output.count < Self.pieceSize, let step = steps.popLast() { write(step, to: &output) }
        return ByteBuffer(bytes: output)
    }

    private mutating func write(_ step: Step, to output: inout [UInt8]) {
        switch step {
        case .value(let value): write(value, to: &output)
        case .bytes(let text): Self.append(text, to: &output)
        case .text(let text, let start):
            let end = Self.escape(text, from: start, to: &output)
            if end < text.endIndex { steps.append(.text(text, end)) } else { output.append(0x22) }
        case .base64(let bytes, let start):
            let end = min(bytes.readableBytes, start + Self.pieceSize / 4 * 3)
            Self.encode(bytes, start..<end, to: &output)
            if end < bytes.readableBytes { steps.append(.base64(bytes, end)) } else { output.append(0x22) }
        case .encoded(var inner):
            guard let piece = inner.next() else { return output.append(0x22) }
            piece.withReadableSpan { span in
                // It is JSON already, so only quotes and backslashes are left to escape.
                for index in span.indices {
                    if span[index] == 0x22 || span[index] == 0x5C { output.append(0x5C) }
                    output.append(span[index])
                }
            }
            steps.append(.encoded(inner))
        }
    }

    private mutating func write(_ value: JSONOutput, to output: inout [UInt8]) {
        switch value {
        case .object(let members):
            output.append(0x7B)
            steps.append(.bytes("}"))
            for (index, member) in members.enumerated().reversed() {
                steps.append(.value(member.value))
                steps.append(.bytes("\":"))
                steps.append(.bytes(member.key))
                steps.append(.bytes(index == 0 ? "\"" : ",\""))
            }
        case .array(let elements):
            output.append(0x5B)
            steps.append(.bytes("]"))
            for (index, element) in elements.enumerated().reversed() {
                steps.append(.value(element))
                if index > 0 { steps.append(.bytes(",")) }
            }
        case .string(let text):
            output.append(0x22)
            steps.append(.text(text, text.startIndex))
        case .integer(let number): output += Array(String(number).utf8)
        case .boolean(let isTrue): Self.append(isTrue ? "true" : "false", to: &output)
        case .null: Self.append("null", to: &output)
        case .base64(let bytes):
            output.append(0x22)
            steps.append(.base64(bytes, 0))
        case .encoded(let value):
            output.append(0x22)
            steps.append(.encoded(JSONPieces(value)))
        }
    }

    private static func append(_ text: StaticString, to output: inout [UInt8]) {
        for byte in text.description.utf8 { output.append(byte) }
    }

    /// Writes until the piece is full, and returns where to go on.
    private static func escape(_ text: String, from start: String.Index, to output: inout [UInt8]) -> String.Index {
        let bytes = text.utf8
        var index = start
        while index < bytes.endIndex, output.count < pieceSize {
            let byte = bytes[index]
            if byte < 0x80 {
                switch byte {
                case 0x22, 0x5C: output += [0x5C, byte]
                case 0x0A: output += [0x5C, 0x6E]
                case 0x0D: output += [0x5C, 0x72]
                case 0x09: output += [0x5C, 0x74]
                case ..<0x20, 0x7F: escape(UInt16(byte), to: &output)
                default: output.append(byte)
                }
                index = bytes.index(after: index)
            } else {
                let scalar = text.unicodeScalars[index]
                if isHidden(scalar) {
                    for unit in UTF16.encode(scalar)! { escape(unit, to: &output) }
                } else {
                    output += UTF8.encode(scalar)!
                }
                index = text.unicodeScalars.index(after: index)
            }
        }
        return index
    }

    private static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator: true
        default: false
        }
    }

    private static func escape(_ unit: UInt16, to output: inout [UInt8]) {
        func digit(_ shift: UInt16) -> UInt8 {
            let value = UInt8(unit >> shift & 15)
            return value < 10 ? value + 0x30 : value - 10 + 0x61
        }
        output += [0x5C, 0x75, digit(12), digit(8), digit(4), digit(0)]
    }

    /// `range` starts at a multiple of three.
    private static func encode(_ bytes: ByteBuffer, _ range: Range<Int>, to output: inout [UInt8]) {
        func character(_ value: UInt8) -> UInt8 {
            switch value {
            case 0..<26: value + 0x41
            case 26..<52: value - 26 + 0x61
            case 52..<62: value - 52 + 0x30
            case 62: 0x2B
            default: 0x2F
            }
        }
        bytes.withReadableSpan { span in
            for index in stride(from: range.lowerBound, to: range.upperBound, by: 3) {
                let left = range.upperBound - index
                let (a, b, c) = (span[index], left > 1 ? span[index + 1] : 0, left > 2 ? span[index + 2] : 0)
                output.append(character(a >> 2))
                output.append(character((a & 3) << 4 | b >> 4))
                output.append(left > 1 ? character((b & 15) << 2 | c >> 6) : 0x3D)
                output.append(left > 2 ? character(c & 63) : 0x3D)
            }
        }
    }
}
