package import HTTPCore

/// A character set, from its name in a message.
package enum Charset: Sendable, Equatable {
    case utf8
    case usASCII
    case iso8859_1
    case iso8859_15
    case windows1252
    /// Any other name, in lower case. The system may or may not know it.
    case other([UInt8])

    /// Case doesn't matter. The name must not have quotes or white space around it.
    package init(name: Span<UInt8>) {
        func isOne(of names: StaticString...) -> Bool { names.contains { ASCII.equalsCaseInsensitive(name, $0) } }
        if isOne(of: "utf-8", "utf8") {
            self = .utf8
        } else if isOne(of: "us-ascii", "ascii", "ansi_x3.4-1968") {
            self = .usASCII
        } else if isOne(of: "iso-8859-1", "iso8859-1", "iso_8859-1", "latin1") {
            self = .iso8859_1
        } else if isOne(of: "iso-8859-15", "iso8859-15", "iso_8859-15", "latin-9", "latin9") {
            self = .iso8859_15
        } else if isOne(of: "windows-1252", "cp1252") {
            self = .windows1252
        } else {
            // One byte more than the longest name is enough to refuse it.
            var bytes: [UInt8] = []
            for index in 0..<min(name.count, Iconv.longestName + 1) { bytes.append(ASCII.lowercased(name[index])) }
            self = .other(bytes)
        }
    }
}

/// Converts text to UTF-8 as a stream, in constant memory.
///
/// The output is always valid UTF-8. Invalid input becomes U+FFFD and never stops it. The output
/// may hold any character, including NUL and control characters.
///
/// It can't be copied, because the system's converter can't.
package struct CharsetConverter: ~Copyable, Sendable {
    private enum Method: Sendable {
        case utf8
        case singleByte(Charset)
        case system
    }

    /// Input handled at once, so that output is never reserved for a whole large body.
    private static let pieceSize = 4096

    private let method: Method
    private var utf8: UTF8Checker
    private var system: SystemConverter?

    /// The character set is unknown, so the text is a guess: UTF-8 where it is valid, and
    /// Windows-1252 for the other bytes.
    package let isGuessed: Bool

    package init(from charset: Charset) {
        var opened: SystemConverter?
        switch charset {
        case .utf8: method = .utf8
        case .usASCII, .iso8859_1, .iso8859_15, .windows1252: method = .singleByte(charset)
        case .other(let name):
            opened = SystemConverter(name: name)
            method = opened == nil ? .utf8 : .system
        }
        if case .other = charset, case .utf8 = method { isGuessed = true } else { isGuessed = false }
        utf8 = UTF8Checker(guesses: isGuessed)
        system = opened
    }

    /// Converts `bytes` and appends the result to `output`. A character cut off at the end is held
    /// until the next call.
    package mutating func convert(_ bytes: Span<UInt8>, into output: inout ByteBuffer) {
        var start = 0
        while start < bytes.count {
            let end = min(start + Self.pieceSize, bytes.count)
            convertPiece(bytes.extracting(start..<end), into: &output)
            start = end
        }
    }

    /// Appends what was held back waiting for more input. Call it once, at the end of the text.
    package mutating func finish(into output: inout ByteBuffer) {
        system?.finish(into: &output)
        utf8.finish(into: &output)
    }

    private mutating func convertPiece(_ bytes: Span<UInt8>, into output: inout ByteBuffer) {
        switch method {
        case .utf8:
            utf8.add(bytes, to: &output)
        case .singleByte(let charset):
            output.withWriter(reservingCapacity: 3 * bytes.count) { writer in
                for index in bytes.indices { writer.append(utf8Of: SingleByte.character(bytes[index], in: charset)) }
            }
        case .system:
            system?.add(bytes, to: &output)
        }
    }
}

/// The character sets with one byte per character that need no library.
private enum SingleByte {
    /// Windows-1252 from 0x80 to 0x9F. Five bytes have no character.
    private static let windows1252: [UInt16] = [
        0x20AC, 0xFFFD, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021,
        0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0xFFFD, 0x017D, 0xFFFD,
        0xFFFD, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014,
        0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0xFFFD, 0x017E, 0x0178,
    ]

    static func character(_ byte: UInt8, in charset: Charset) -> UInt16 {
        guard byte >= 0x80 else { return UInt16(byte) }
        switch charset {
        case .usASCII:
            return 0xFFFD
        case .iso8859_15:
            return switch byte {
            case 0xA4: 0x20AC
            case 0xA6: 0x0160
            case 0xA8: 0x0161
            case 0xB4: 0x017D
            case 0xB8: 0x017E
            case 0xBC: 0x0152
            case 0xBD: 0x0153
            case 0xBE: 0x0178
            default: UInt16(byte)
            }
        default:
            // ISO-8859-1 has only control characters from 0x80 to 0x9F. Mail that uses them is
            // really Windows-1252, and browsers read it that way too.
            return byte < 0xA0 ? windows1252[Int(byte) - 0x80] : UInt16(byte)
        }
    }
}

extension ByteBuffer.Writer {
    /// Appends a character of at most U+FFFF, in up to three bytes.
    fileprivate mutating func append(utf8Of character: UInt16) {
        if character < 0x80 {
            append(UInt8(character))
        } else if character < 0x800 {
            append(0xC0 | UInt8(character >> 6), 0x80 | UInt8(character & 0x3F))
        } else {
            append(0xE0 | UInt8(character >> 12), 0x80 | UInt8(character >> 6 & 0x3F))
            append(0x80 | UInt8(character & 0x3F))
        }
    }
}

/// Passes valid UTF-8 through and replaces the rest: overlong forms, surrogates, characters over
/// U+10FFFF and cut-off characters. One U+FFFD stands for each longest valid beginning of a
/// character, as Unicode recommends.
private struct UTF8Checker: Sendable {
    /// Take invalid bytes as Windows-1252 instead of replacing them.
    let guesses: Bool
    /// The beginning of a character, last byte lowest.
    private var held: UInt32 = 0
    private var heldCount = 0
    /// Bytes in the character that was begun.
    private var length = 0
    /// What the next byte may be.
    private var allowed: ClosedRange<UInt8> = 0x80...0xBF

    init(guesses: Bool) { self.guesses = guesses }

    mutating func add(_ bytes: Span<UInt8>, to output: inout ByteBuffer) {
        output.withWriter(reservingCapacity: 3 * (heldCount + bytes.count)) { writer in
            for index in bytes.indices { add(bytes[index], to: &writer) }
        }
    }

    mutating func add(_ bytes: ArraySlice<UInt8>, to output: inout ByteBuffer) {
        output.withWriter(reservingCapacity: 3 * (heldCount + bytes.count)) { writer in
            for byte in bytes { add(byte, to: &writer) }
        }
    }

    mutating func finish(into output: inout ByteBuffer) {
        output.withWriter(reservingCapacity: 3 * heldCount) { rejectHeld(to: &$0) }
    }

    private mutating func add(_ byte: UInt8, to output: inout ByteBuffer.Writer) {
        if heldCount > 0 {
            if allowed.contains(byte) {
                held = held << 8 | UInt32(byte)
                heldCount += 1
                allowed = 0x80...0xBF
                if heldCount == length {
                    for index in 0..<length { output.append(heldByte(index)) }
                    heldCount = 0
                }
                return
            }
            rejectHeld(to: &output)
        }
        switch byte {
        case 0x00...0x7F: output.append(byte)
        case 0xC2...0xDF: begin(byte, length: 2)
        case 0xE0: begin(byte, length: 3, allowed: 0xA0...0xBF)   // less would be overlong
        case 0xED: begin(byte, length: 3, allowed: 0x80...0x9F)   // more would be a surrogate
        case 0xE1...0xEF: begin(byte, length: 3)
        case 0xF0: begin(byte, length: 4, allowed: 0x90...0xBF)   // less would be overlong
        case 0xF1...0xF3: begin(byte, length: 4)
        case 0xF4: begin(byte, length: 4, allowed: 0x80...0x8F)   // more would be over U+10FFFF
        default:
            begin(byte, length: 1)
            rejectHeld(to: &output)
        }
    }

    private mutating func begin(_ byte: UInt8, length: Int, allowed: ClosedRange<UInt8> = 0x80...0xBF) {
        held = UInt32(byte)
        heldCount = 1
        self.length = length
        self.allowed = allowed
    }

    private mutating func rejectHeld(to output: inout ByteBuffer.Writer) {
        guard heldCount > 0 else { return }
        if guesses {
            for index in 0..<heldCount {
                output.append(utf8Of: SingleByte.character(heldByte(index), in: .windows1252))
            }
        } else {
            output.append(utf8Of: 0xFFFD)
        }
        heldCount = 0
    }

    private func heldByte(_ index: Int) -> UInt8 {
        UInt8(truncatingIfNeeded: held >> UInt32(8 * (heldCount - 1 - index)))
    }
}

/// Feeds the system's converter through small buffers of fixed size.
private struct SystemConverter: ~Copyable, Sendable {
    private static let inputSize = 1024
    /// Longer than any character. A longer unfinished one is invalid.
    private static let longestCharacter = 32

    private var iconv: Iconv
    private var shifted: ShiftedCharset?
    /// Bytes skipped when a character is invalid, so that UTF-16 and UTF-32 stay aligned.
    private let unit: Int
    /// Bytes not converted yet. Between calls, only the beginning of a character.
    private var input: [UInt8] = []
    private var converted = [UInt8](repeating: 0, count: 4096)
    /// The system's output is checked too, so ours is valid whatever the library does.
    private var checker = UTF8Checker(guesses: false)

    init?(name: [UInt8]) {
        let shifted = ShiftedCharset(name: name)
        let systemName = shifted.map { Array($0.output.utf8) } ?? name
        guard let iconv = Iconv(name: systemName) else { return nil }
        self.iconv = iconv
        self.shifted = shifted
        func isOne(of prefixes: String...) -> Bool { prefixes.contains { systemName.starts(with: $0.utf8) } }
        unit = if isOne(of: "utf-16", "utf16", "ucs-2", "iso-10646-ucs-2") {
            2
        } else if isOne(of: "utf-32", "utf32", "ucs-4", "iso-10646-ucs-4") {
            4
        } else {
            1
        }
        input.reserveCapacity(Self.inputSize)
    }

    mutating func add(_ bytes: Span<UInt8>, to output: inout ByteBuffer) {
        var index = 0
        while index < bytes.count {
            while index < bytes.count, input.count <= Self.inputSize - ShiftedCharset.maximumOutput {
                if shifted == nil { input.append(bytes[index]) } else { shifted?.add(bytes[index], to: &input) }
                index += 1
            }
            convertInput(isLast: false, into: &output)
        }
    }

    mutating func finish(into output: inout ByteBuffer) {
        shifted?.finish(to: &input)
        convertInput(isLast: true, into: &output)
        write(iconv.finish(into: &converted), to: &output)
        checker.finish(into: &output)
    }

    /// Converts all of the input except an unfinished character, or everything when `isLast`.
    private mutating func convertInput(isLast: Bool, into output: inout ByteBuffer) {
        var start = 0
        while start < input.count {
            let (used, written, stop) = iconv.convert(&input, from: start, into: &converted)
            write(written, to: &output)
            start += used
            // More of the same, as long as it gets somewhere.
            if stop == .outputFull, used > 0 || written > 0 { continue }
            if start == input.count { break }
            if stop == .incompleteCharacter, !isLast, input.count - start < Self.longestCharacter { break }
            checker.finish(into: &output)
            output.append("\u{FFFD}")
            start = min(start + unit, input.count)
        }
        input.removeFirst(start)
    }

    private mutating func write(_ count: Int, to output: inout ByteBuffer) {
        checker.add(converted[..<count], to: &output)
    }
}
