/// Rewrites a character set in which bytes depend on what came before, as one in which they don't.
///
/// The system's converter can't be trusted with those in pieces: macOS forgets a shift or a byte
/// order at the end of some pieces and at every error, and then shows the rest of the text wrong.
enum ShiftedCharset: Sendable {
    case shifts(ShiftRemover)
    case utf7(UTF7Decoder)
    case byteOrder(ByteOrderReader)

    /// Most bytes appended for one byte of input.
    static let maximumOutput = 16

    /// Returns `nil` for a character set that needs no rewriting. `name` is in lower case.
    init?(name: [UInt8]) {
        switch String(decoding: name, as: UTF8.self) {
        case "iso-2022-jp", "csiso2022jp", "iso-2022-jp-1", "iso2022-jp", "iso2022-jp1": self = .shifts(.iso2022JP)
        case "iso-2022-kr", "csiso2022kr", "iso2022-kr": self = .shifts(.iso2022KR)
        case "hz-gb-2312", "hz", "hz-gb2312", "hz8": self = .shifts(.hz)
        case "utf-7", "utf7", "unicode-1-1-utf-7": self = .utf7(UTF7Decoder())
        case "utf-16", "utf16": self = .byteOrder(ByteOrderReader(unit: 2))
        case "utf-32", "utf32": self = .byteOrder(ByteOrderReader(unit: 4))
        default: return nil
        }
    }

    /// The character set of the rewritten bytes.
    var output: String {
        switch self {
        case .shifts(let remover): remover.output
        case .utf7: "utf-16be"
        case .byteOrder(let reader): reader.unit == 2 ? "utf-16be" : "utf-32be"
        }
    }

    mutating func add(_ byte: UInt8, to output: inout [UInt8]) {
        switch self {
        case .shifts(var remover):
            remover.add(byte, to: &output)
            self = .shifts(remover)
        case .utf7(var decoder):
            decoder.add(byte, to: &output)
            self = .utf7(decoder)
        case .byteOrder(var reader):
            reader.add(byte, to: &output)
            self = .byteOrder(reader)
        }
    }

    /// Appends what was held back. Call it once, at the end of the text.
    mutating func finish(to output: inout [UInt8]) {
        switch self {
        case .shifts(var remover): remover.finish(to: &output)
        case .utf7(var decoder): decoder.finish(to: &output)
        case .byteOrder(var reader): reader.finish(to: &output)
        }
    }
}

/// Turns 7-bit text with shift sequences into the EUC form of the same characters, where the high
/// bit marks them instead: ISO-2022-JP (RFC 1468), ISO-2022-KR (RFC 1557) and HZ (RFC 1843).
struct ShiftRemover: Sendable {
    private enum Mode: Sendable {
        case ascii
        /// One byte per character, after 0x8E in EUC-JP.
        case katakana
        case twoBytes
        /// Two bytes, after 0x8F in EUC-JP.
        case supplement
    }

    private struct Shift: Sendable {
        var sequence: [UInt8]
        /// The mode that follows, or `nil` to stay in the same one.
        var mode: Mode?
        /// Text that the sequence stands for.
        var text: UInt8?

        init(_ sequence: String, _ mode: Mode? = nil, text: UInt8? = nil) {
            self.sequence = Array(sequence.utf8)
            self.mode = mode
            self.text = text
        }
    }

    /// Not a character in any EUC set, so it becomes U+FFFD.
    private static let invalid: UInt8 = 0xFF

    /// JIS X 0201 Roman (`(J`) is taken for ASCII, as is usual.
    static let iso2022JP = ShiftRemover(output: "euc-jp", shifts: [
        Shift("\u{1B}(B", .ascii), Shift("\u{1B}(J", .ascii), Shift("\u{1B}(I", .katakana),
        Shift("\u{1B}$@", .twoBytes), Shift("\u{1B}$B", .twoBytes), Shift("\u{1B}$(D", .supplement),
    ])
    static let iso2022KR = ShiftRemover(output: "euc-kr", shifts: [
        Shift("\u{1B}$)C"), Shift("\u{0E}", .twoBytes), Shift("\u{0F}", .ascii),
    ])
    static let hz = ShiftRemover(output: "gb2312", shifts: [
        Shift("~{", .twoBytes), Shift("~}", .ascii), Shift("~~", text: 0x7E), Shift("~\n"),
    ])

    let output: String
    private let shifts: [Shift]
    private var mode = Mode.ascii
    /// The first of two bytes.
    private var lead: UInt8?
    /// The beginning of a shift sequence.
    private var held: [UInt8] = []

    private init(output: String, shifts: [Shift]) {
        self.output = output
        self.shifts = shifts
    }

    mutating func add(_ byte: UInt8, to output: inout [UInt8]) {
        // The second byte of a character may look like the start of a sequence in HZ.
        let mayStart = (lead == nil || byte < 0x21 || byte > 0x7E) && shifts.contains { $0.sequence[0] == byte }
        if mayStart || !held.isEmpty {
            let sequence = held + [byte]
            if let shift = shifts.first(where: { $0.sequence == sequence }) {
                held = []
                endCharacter(to: &output)
                if let next = shift.mode { mode = next }
                if let text = shift.text { output.append(text) }
                return
            }
            if shifts.contains(where: { $0.sequence.starts(with: sequence) }) {
                held = sequence
                return
            }
            if !held.isEmpty {
                // Not a sequence after all, so it is text. This byte may still start one.
                releaseHeld(to: &output)
                add(byte, to: &output)
                return
            }
        }
        addText(byte, to: &output)
    }

    mutating func finish(to output: inout [UInt8]) {
        releaseHeld(to: &output)
        endCharacter(to: &output)
    }

    private mutating func releaseHeld(to output: inout [UInt8]) {
        let bytes = held
        held = []
        for byte in bytes { addText(byte, to: &output) }
    }

    private mutating func addText(_ byte: UInt8, to output: inout [UInt8]) {
        guard byte >= 0x21, byte <= 0x7E, mode != .ascii else {
            endCharacter(to: &output)
            output.append(byte < 0x80 ? byte : Self.invalid)
            return
        }
        if mode == .katakana {
            output.append(0x8E)
            output.append(byte | 0x80)
        } else if let first = lead {
            lead = nil
            if mode == .supplement { output.append(0x8F) }
            output.append(first | 0x80)
            output.append(byte | 0x80)
        } else {
            lead = byte
        }
    }

    /// Marks half a character as invalid.
    private mutating func endCharacter(to output: inout [UInt8]) {
        guard lead != nil else { return }
        lead = nil
        output.append(Self.invalid)
    }
}

/// Turns UTF-7 (RFC 2152) into big-endian UTF-16.
struct UTF7Decoder: Sendable {
    /// Half of a character, so it becomes U+FFFD.
    private static let invalid: [UInt8] = [0xDC, 0x00]

    private var isBase64 = false
    /// Nothing followed the `+` yet.
    private var isEmpty = false
    private var bits: UInt32 = 0
    private var bitCount = 0

    mutating func add(_ byte: UInt8, to output: inout [UInt8]) {
        if isBase64 {
            if let value = Self.base64Value(byte) {
                isEmpty = false
                bits = bits << 6 | UInt32(value)
                bitCount += 6
                if bitCount >= 16 {
                    bitCount -= 16
                    output.append(UInt8(truncatingIfNeeded: bits >> UInt32(bitCount + 8)))
                    output.append(UInt8(truncatingIfNeeded: bits >> UInt32(bitCount)))
                }
                return
            }
            let wasEmpty = isEmpty
            finish(to: &output)
            if byte == 0x2D {
                if wasEmpty { output += [0, 0x2B] }   // `+-` is a plus sign
                return
            }
        }
        if byte == 0x2B {
            isBase64 = true
            isEmpty = true
        } else {
            output += byte < 0x80 ? [0, byte] : Self.invalid
        }
    }

    mutating func finish(to output: inout [UInt8]) {
        // Fewer than 6 bits are left after whole characters.
        if isBase64, bitCount >= 6 { output += Self.invalid }
        isBase64 = false
        bits = 0
        bitCount = 0
    }

    private static func base64Value(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x41...0x5A: byte - 0x41
        case 0x61...0x7A: byte - 0x61 + 26
        case 0x30...0x39: byte - 0x30 + 52
        case 0x2B: 62
        case 0x2F: 63
        default: nil
        }
    }
}

/// Reads the byte order mark of UTF-16 or UTF-32, and turns the text into big-endian order. Text
/// without a mark is big-endian already (RFC 2781 section 4.3).
struct ByteOrderReader: Sendable {
    /// Bytes in a code unit.
    let unit: Int
    private var isLittleEndian = false
    private var isFirst = true
    private var held: [UInt8] = []

    init(unit: Int) { self.unit = unit }

    mutating func add(_ byte: UInt8, to output: inout [UInt8]) {
        held.append(byte)
        guard held.count == unit else { return }
        let zeros = [UInt8](repeating: 0, count: unit - 2)
        if isFirst, held == [0xFF, 0xFE] + zeros {
            isLittleEndian = true
        } else if !isFirst || held != zeros + [0xFE, 0xFF] {
            finish(to: &output)
        }
        isFirst = false
        held.removeAll(keepingCapacity: true)
    }

    mutating func finish(to output: inout [UInt8]) {
        if isLittleEndian { output.append(contentsOf: held.reversed()) } else { output.append(contentsOf: held) }
    }
}
