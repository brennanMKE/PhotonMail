package import HTTPCore

/// Decodes a body's `Content-Transfer-Encoding` as a stream, in constant memory.
///
/// Damaged input never stops it: it decodes what it can and sets ``isDamaged``.
package struct TransferDecoder: Sendable {
    package enum Encoding: Sendable, Equatable {
        case base64
        case quotedPrintable
        /// `7bit`, `8bit` and `binary`: bytes pass through unchanged.
        case identity
    }

    private enum State: Sendable {
        case base64(Base64Decoder)
        case quotedPrintable(QuotedPrintableDecoder)
        case identity
    }

    private var state: State

    package init(_ encoding: Encoding) {
        switch encoding {
        case .base64: state = .base64(Base64Decoder())
        case .quotedPrintable: state = .quotedPrintable(QuotedPrintableDecoder())
        case .identity: state = .identity
        }
    }

    /// The input didn't follow its encoding, so the output may differ from what was sent.
    package var isDamaged: Bool {
        switch state {
        case .base64(let decoder): decoder.isDamaged
        case .quotedPrintable(let decoder): decoder.isDamaged
        case .identity: false
        }
    }

    /// Most bytes that ``decode(_:into:)`` appends for `count` bytes of input, and that
    /// ``finish(into:)`` appends for none.
    package static func maximumOutput(for count: Int) -> Int { count + QuotedPrintableDecoder.maximumHeld }

    /// Decodes `bytes` and appends the result to `output`.
    package mutating func decode(_ bytes: Span<UInt8>, into output: inout ByteBuffer) {
        guard bytes.count > 0 else { return }
        switch state {
        case .base64(var decoder):
            output.withWriter(reservingCapacity: Self.maximumOutput(for: bytes.count)) { writer in
                for index in bytes.indices { decoder.add(bytes[index], to: &writer) }
            }
            state = .base64(decoder)
        case .quotedPrintable(var decoder):
            output.withWriter(reservingCapacity: Self.maximumOutput(for: bytes.count)) { writer in
                for index in bytes.indices { decoder.add(bytes[index], to: &writer) }
            }
            state = .quotedPrintable(decoder)
        case .identity:
            output.append(contentsOf: bytes)
        }
    }

    /// Appends what was held back waiting for more input. Call it once, at the end of the body.
    package mutating func finish(into output: inout ByteBuffer) {
        switch state {
        case .base64(var decoder):
            output.withWriter(reservingCapacity: Self.maximumOutput(for: 0)) { decoder.finish(to: &$0) }
            state = .base64(decoder)
        case .quotedPrintable(var decoder):
            output.withWriter(reservingCapacity: Self.maximumOutput(for: 0)) { decoder.finish(to: &$0) }
            state = .quotedPrintable(decoder)
        case .identity:
            break
        }
    }
}

/// Base64 (RFC 2045 section 6.8).
private struct Base64Decoder: Sendable {
    var isDamaged = false
    /// Up to three characters' bits, lowest last.
    private var bits: UInt32 = 0
    private var count = 0
    /// Padding was seen: the data is over.
    private var hasEnded = false

    mutating func add(_ byte: UInt8, to output: inout ByteBuffer.Writer) {
        let value: UInt8
        switch byte {
        case 0x41...0x5A: value = byte - 0x41
        case 0x61...0x7A: value = byte - 0x61 + 26
        case 0x30...0x39: value = byte - 0x30 + 52
        case 0x2B: value = 62
        case 0x2F: value = 63
        case 0x3D:
            if !hasEnded { end(to: &output) }
            return
        case 0x0D, 0x0A, 0x20, 0x09: return
        default:
            isDamaged = true   // RFC 2045: ignore characters outside the alphabet
            return
        }
        guard !hasEnded else {
            isDamaged = true
            return
        }
        bits = bits << 6 | UInt32(value)
        count += 1
        if count == 4 {
            output.append(UInt8(truncatingIfNeeded: bits >> 16), UInt8(truncatingIfNeeded: bits >> 8))
            output.append(UInt8(truncatingIfNeeded: bits))
            bits = 0
            count = 0
        }
    }

    mutating func finish(to output: inout ByteBuffer.Writer) {
        guard !hasEnded, count > 0 else { return }
        isDamaged = true   // the padding is missing
        end(to: &output)
    }

    private mutating func end(to output: inout ByteBuffer.Writer) {
        hasEnded = true
        switch count {
        case 2: output.append(UInt8(truncatingIfNeeded: bits >> 4))
        case 3: output.append(UInt8(truncatingIfNeeded: bits >> 10), UInt8(truncatingIfNeeded: bits >> 2))
        default: isDamaged = true   // padding with nothing, or too little, to pad
        }
        count = 0
    }
}

/// Quoted-printable (RFC 2045 section 6.7).
private struct QuotedPrintableDecoder: Sendable {
    /// White space held back in case the line ends after it. A longer run is passed on, so it isn't
    /// removed even at the end of a line.
    static let maximumSpaces = 128
    /// Most bytes held between calls: `=`, spaces and a CR.
    static let maximumHeld = maximumSpaces + 3

    private enum State: Sendable {
        case text
        /// A CR that may start a line ending.
        case carriageReturn
        /// `=`, then possibly white space.
        case escape
        case escapeDigit(UInt8)
        /// `=`, possibly white space, and a CR.
        case escapeCarriageReturn
    }

    var isDamaged = false
    private var state = State.text
    private var spaces: [UInt8] = []

    mutating func add(_ byte: UInt8, to output: inout ByteBuffer.Writer) {
        switch state {
        case .text:
            addText(byte, to: &output)
        case .carriageReturn:
            state = .text
            if byte == 0x0A {
                spaces.removeAll(keepingCapacity: true)
                output.append(0x0D, 0x0A)
            } else {
                isDamaged = true
                writeSpaces(to: &output)
                output.append(0x0D)
                addText(byte, to: &output)
            }
        case .escape:
            if byte == 0x0D {
                state = .escapeCarriageReturn
            } else if byte == 0x0A {
                isDamaged = true
                endSoftBreak()
            } else if byte == 0x20 || byte == 0x09, spaces.count < Self.maximumSpaces {
                spaces.append(byte)
            } else if spaces.isEmpty, Self.hexValue(byte) != nil {
                state = .escapeDigit(byte)
            } else {
                abandonEscape(to: &output)
                addText(byte, to: &output)
            }
        case .escapeDigit(let first):
            state = .text
            if let high = Self.hexValue(first), let low = Self.hexValue(byte) {
                output.append(high << 4 | low)
            } else {
                isDamaged = true
                output.append(0x3D, first)
                addText(byte, to: &output)
            }
        case .escapeCarriageReturn:
            if byte == 0x0A {
                endSoftBreak()
            } else {
                abandonEscape(to: &output)
                output.append(0x0D)
                addText(byte, to: &output)
            }
        }
    }

    mutating func finish(to output: inout ByteBuffer.Writer) {
        switch state {
        case .text:
            break
        case .carriageReturn:
            isDamaged = true
            writeSpaces(to: &output)
            output.append(0x0D)
        case .escape, .escapeCarriageReturn:
            isDamaged = true   // a soft line break with nothing after it
        case .escapeDigit(let first):
            isDamaged = true
            output.append(0x3D, first)
        }
        state = .text
        spaces = []
    }

    private mutating func addText(_ byte: UInt8, to output: inout ByteBuffer.Writer) {
        switch byte {
        case 0x3D:
            writeSpaces(to: &output)
            state = .escape
        case 0x0D:
            state = .carriageReturn
        case 0x0A:
            isDamaged = true
            spaces.removeAll(keepingCapacity: true)
            output.append(0x0A)
        case 0x20, 0x09:
            if spaces.count == Self.maximumSpaces { writeSpaces(to: &output) }
            spaces.append(byte)
        default:
            if byte < 0x20 || byte > 0x7E { isDamaged = true }
            writeSpaces(to: &output)
            output.append(byte)
        }
    }

    private mutating func endSoftBreak() {
        spaces.removeAll(keepingCapacity: true)
        state = .text
    }

    /// Writes an `=` that started no valid escape, with what followed it, so no text is lost.
    private mutating func abandonEscape(to output: inout ByteBuffer.Writer) {
        isDamaged = true
        state = .text
        output.append(0x3D)
        writeSpaces(to: &output)
    }

    private mutating func writeSpaces(to output: inout ByteBuffer.Writer) {
        guard !spaces.isEmpty else { return }
        for space in spaces { output.append(space) }
        spaces.removeAll(keepingCapacity: true)
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: byte - 0x30
        case 0x41...0x46: byte - 0x41 + 10
        case 0x61...0x66: byte - 0x61 + 10
        default: nil
        }
    }
}
