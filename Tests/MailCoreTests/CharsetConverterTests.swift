import HTTPCore
import MailCore
import MailTestSupport
import Testing

@Suite struct CharsetConverterTests {
    struct Converted: Equatable {
        var bytes: [UInt8]
        var isGuessed: Bool
        var text: String { String(decoding: bytes, as: UTF8.self) }
    }
    enum Never: Error, Equatable {}

    static func charset(_ name: String) -> Charset {
        ByteBuffer(bytes: name.utf8).withReadableSpan { Charset(name: $0) }
    }

    static func convert(_ pieces: [ArraySlice<UInt8>], from charset: Charset) -> Converted {
        var converter = CharsetConverter(from: charset)
        var output = ByteBuffer()
        for piece in pieces { ByteBuffer(bytes: piece).withReadableSpan { converter.convert($0, into: &output) } }
        converter.finish(into: &output)
        return Converted(bytes: output.withReadableSpan { span in span.indices.map { span[$0] } }, isGuessed: converter.isGuessed)
    }

    /// Converts `input` with every cut, which must all agree, and returns the result.
    static func convertEveryWay(_ input: [UInt8], from name: String) -> Converted {
        let charset = charset(name)
        let mismatch = SplitCheck.mismatch(in: input) { (pieces) throws(Never) -> Converted in convert(pieces, from: charset) }
        #expect(mismatch == nil, "\(name)")
        let result = convert([input[...]], from: charset)
        #expect(String(validating: result.bytes, as: UTF8.self) != nil, "\(name): output is not UTF-8")
        return result
    }

    @Test func namesIgnoreCase() {
        #expect(Self.charset("UTF-8") == .utf8 && Self.charset("utf8") == .utf8)
        #expect(Self.charset("US-ASCII") == .usASCII)
        #expect(Self.charset("ISO-8859-1") == .iso8859_1 && Self.charset("Latin1") == .iso8859_1)
        #expect(Self.charset("iso-8859-15") == .iso8859_15)
        #expect(Self.charset("Windows-1252") == .windows1252)
        #expect(Self.charset("KOI8-R") == .other(Array("koi8-r".utf8)))
    }

    @Test(arguments: [
        ("us-ascii", [0x41, 0x80, 0xE9, 0x7F, 0x00], "A\u{FFFD}\u{FFFD}\u{7F}\0"),
        ("iso-8859-1", [0x41, 0xA0, 0xA4, 0xE9, 0xFF], "A\u{A0}\u{A4}\u{E9}\u{FF}"),
        ("iso-8859-1", [0x93, 0x81, 0x94], "\u{201C}\u{FFFD}\u{201D}"),
        ("iso-8859-15", [0xA3, 0xA4, 0xA6, 0xA8, 0xB4, 0xB8, 0xBC, 0xBD, 0xBE, 0xE9],
         "\u{A3}\u{20AC}\u{160}\u{161}\u{17D}\u{17E}\u{152}\u{153}\u{178}\u{E9}"),
        ("windows-1252", [0x80, 0x8D, 0x92, 0x99, 0x9F, 0xE9], "\u{20AC}\u{FFFD}\u{2019}\u{2122}\u{178}\u{E9}"),
    ] as [(String, [UInt8], String)])
    func singleByteSets(name: String, input: [UInt8], text: String) {
        let result = Self.convertEveryWay(input, from: name)
        #expect(result.text == text)
        #expect(!result.isGuessed)
    }

    /// Compares every byte with the system's tables, where those have a character.
    @Test(arguments: [("iso-8859-15", "ISO_8859-15:1998", 0xA0), ("windows-1252", "MS-ANSI", 0x80), ("iso-8859-1", "ISO_8859-1:1987", 0xA0)])
    func singleByteSetsMatchTheSystem(name: String, systemName: String, first: Int) {
        let system = Self.charset(systemName)
        guard case .other = system else { Issue.record("\(systemName) isn't from the system"); return }
        for byte in Array(0..<0x80) + Array(first..<0x100) {
            let expected = Self.convert([[UInt8(byte)]], from: system)
            #expect(!expected.isGuessed)
            #expect(Self.convert([[UInt8(byte)]], from: Self.charset(name)).text == expected.text, "byte \(byte)")
        }
    }

    @Test(arguments: [
        ([0x63, 0xC3, 0xA9, 0xE2, 0x82, 0xAC, 0xF0, 0x9F, 0x98, 0x80], "c\u{E9}\u{20AC}\u{1F600}"),
        ([0xC0, 0xAF], "\u{FFFD}\u{FFFD}"),                                  // overlong
        ([0xE0, 0x80, 0xAF], "\u{FFFD}\u{FFFD}\u{FFFD}"),
        ([0xF0, 0x80, 0x80, 0xAF], "\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}"),
        ([0xED, 0xA0, 0x80], "\u{FFFD}\u{FFFD}\u{FFFD}"),                    // surrogate
        ([0xF4, 0x90, 0x80, 0x80], "\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}"),      // over U+10FFFF
        ([0xF4, 0x8F, 0xBF, 0xBF, 0xED, 0x9F, 0xBF], "\u{10FFFF}\u{D7FF}"),
        ([0x80, 0x41, 0xFF], "\u{FFFD}A\u{FFFD}"),
        ([0xE2, 0x82], "\u{FFFD}"),                                          // cut off
        ([0xE2, 0x82, 0x41], "\u{FFFD}A"),
        ([0xE2, 0x82, 0xC3, 0xA9], "\u{FFFD}\u{E9}"),
    ] as [([UInt8], String)])
    func utf8IsChecked(input: [UInt8], text: String) {
        #expect(Self.convertEveryWay(input, from: "utf-8").text == text)
    }

    @Test(arguments: [
        ("iso-8859-2", [0xB1], "\u{105}"),
        ("koi8-r", [0xF0, 0xD2, 0xC9], "\u{41F}\u{440}\u{438}"),
        ("windows-1251", [0xCF, 0xF0], "\u{41F}\u{440}"),
        ("shift_jis", [0x82, 0xA0, 0x41], "\u{3042}A"),
        ("euc-jp", [0xA4, 0xA2], "\u{3042}"),
        ("iso-2022-jp", [0x1B, 0x24, 0x42, 0x24, 0x22, 0x1B, 0x28, 0x42, 0x41], "\u{3042}A"),
        ("gb2312", [0xC4, 0xE3], "\u{4F60}"),
        ("gb18030", [0xC4, 0xE3, 0x81, 0x30, 0x84, 0x36], "\u{4F60}\u{A5}"),
        ("big5", [0xA7, 0x41], "\u{4F60}"),
        ("euc-kr", [0xB0, 0xA1], "\u{AC00}"),
        ("utf-16be", [0x00, 0x41, 0xD8, 0x3D, 0xDE, 0x00], "A\u{1F600}"),
        // Shifts and byte orders, which are read here and not by the system.
        ("iso-2022-jp", Array("a\u{1B}(I1\u{1B}$@$\"\u{1B}(J~\u{1B}$(D0!\u{1B}(B.".utf8), "a\u{FF71}\u{3042}~\u{4E02}."),
        ("iso-2022-kr", Array("\u{1B}$)Ca\u{0E}0!\u{0F}b".utf8), "a\u{AC00}b"),
        ("hz-gb-2312", Array("a~~~{VP~}~\nb".utf8), "a~\u{4E2D}b"),
        // Other names that macOS knows for the same sets.
        ("iso2022-jp", Array("a\u{1B}$B$\"$$\u{1B}(Bb".utf8), "a\u{3042}\u{3044}b"),
        ("iso2022-jp1", Array("a\u{1B}$B$\"$$\u{1B}(Bb".utf8), "a\u{3042}\u{3044}b"),
        ("iso2022-kr", Array("\u{1B}$)Ca\u{0E}0!0!\u{0F}b".utf8), "a\u{AC00}\u{AC00}b"),
        ("hz-gb2312", Array("a~{VPVP~}b".utf8), "a\u{4E2D}\u{4E2D}b"),
        ("hz8", Array("a~{VPVP~}b".utf8), "a\u{4E2D}\u{4E2D}b"),
        ("utf-7", Array("1+-1 +MEIwQg-a+2D3eAA. +MEI".utf8), "1+1 \u{3042}\u{3042}a\u{1F600}. \u{3042}"),
        ("utf-16", [0x00, 0x41], "A"), ("utf-16", [0xFE, 0xFF, 0x00, 0x41], "A"),
        ("utf-16", [0xFF, 0xFE, 0x41, 0x00, 0x3D, 0xD8, 0x00, 0xDE, 0xFF, 0xFE], "A\u{1F600}\u{FEFF}"),
        ("utf-32", [0xFF, 0xFE, 0x00, 0x00, 0x41, 0x00, 0x00, 0x00], "A"),
        // The text after damage is still right.
        ("iso-2022-jp", Array("\u{1B}$B$\"$\u{1B}(Ba\u{1B}Zb\u{1B}$B$\u{E9}$\"".utf8), "\u{3042}\u{FFFD}a\u{1B}Zb\u{FFFD}\u{FFFD}\u{FFFD}\u{3042}"),
        ("iso-2022-kr", Array("\u{1B}$)C\u{0E}0\u{0F}b\u{0E}0!".utf8), "\u{FFFD}b\u{AC00}"),
        ("utf-7", Array("+MEIw- +2AA-a\u{E9}b".utf8), "\u{3042}\u{FFFD} \u{FFFD}a\u{FFFD}\u{FFFD}b"),
        ("utf-16", [0xFF, 0xFE, 0x00, 0xDC, 0x41, 0x00, 0x42], "\u{FFFD}A\u{FFFD}"),
        // Invalid or cut off.
        ("shift_jis", [0x41, 0xFF, 0x42, 0x82], "A\u{FFFD}B\u{FFFD}"),
        ("euc-kr", [0xFF, 0x41], "\u{FFFD}A"),
        ("utf-16be", [0xDC, 0x00, 0x00, 0x41, 0x00], "\u{FFFD}A\u{FFFD}"),   // stays aligned
        ("utf-32be", [0x00, 0x00, 0xD8, 0x00, 0x00, 0x00, 0x00, 0x41], "\u{FFFD}A"),
    ] as [(String, [UInt8], String)])
    func otherSetsUseTheSystem(name: String, input: [UInt8], text: String) {
        let result = Self.convertEveryWay(input, from: name)
        #expect(result.text == text)
        #expect(!result.isGuessed)
    }

    /// `/` would pass options to the library, and `char` and `wchar_t` depend on the machine. musl knows
    /// those however they are written.
    @Test(arguments: ["x-unknown", "", "utf-16//IGNORE", "../koi8-r", "koi8-r\0", "char", "WCHAR_T", "wchar-t", "(WChart)", "c-har", "-.", String(repeating: "a", count: 10_000)])
    func unknownSetIsGuessed(name: String) {
        let input = Array("caf\u{E9} ".utf8) + [0x63, 0x61, 0x66, 0xE9, 0x20, 0x93, 0x81, 0xE2, 0x82]
        let result = Self.convertEveryWay(input, from: name)
        #expect(result.isGuessed)
        #expect(result.text == "caf\u{E9} caf\u{E9} \u{201C}\u{FFFD}\u{E2}\u{201A}")
    }

    @Test(.timeLimit(.minutes(1)), arguments: [
        "utf-8", "us-ascii", "windows-1252", "x-unknown", "koi8-r", "shift_jis", "euc-jp", "iso-2022-jp", "iso-2022-kr",
        "gb18030", "big5", "euc-kr", "hz-gb-2312", "utf-7", "utf-16", "utf-16le", "utf-32",
    ])
    func randomBytesGiveTheSameTextForEveryCut(name: String) {
        var random = SeededGenerator(state: 18)
        let common: [UInt8] = [0x1B, 0x24, 0x28, 0x42, 0x41, 0x2B, 0x2D, 0x7E, 0x7B, 0x00, 0xD8, 0xE2, 0x82, 0xED, 0xF0, 0x0E]
        for _ in 0..<100 {
            let input = (0..<40).map { _ in Bool.random(using: &random) ? common.randomElement(using: &random)! : UInt8.random(in: 0...255, using: &random) }
            let result = Self.convertEveryWay(input, from: name)
            if name == "utf-8" { #expect(result.text == String(decoding: input, as: UTF8.self)) }
        }
    }

    /// 8 MiB through one small output buffer, in pieces that cut characters.
    @Test(.timeLimit(.minutes(1)), arguments: [
        ("utf-8", [0xE2, 0x82, 0xAC], 3), ("windows-1252", [0x80, 0x41, 0x42], 5), ("euc-jp", [0xA4, 0xA2, 0x41], 4),
        ("x-unknown", [0xE2, 0x82, 0xAC], 3),
    ] as [(String, [UInt8], Int)])
    func longBodyUsesConstantMemory(name: String, unit: [UInt8], convertedCount: Int) {
        // 1000 bytes don't divide by 3, but three pieces do.
        let whole = (0..<1000).flatMap { _ in unit }
        let pieces = [0, 1000, 2000].map { ByteBuffer(bytes: whole[$0..<($0 + 1000)]) }
        let rounds = (8 << 20) / whole.count
        var converter = CharsetConverter(from: Self.charset(name))
        var output = ByteBuffer(capacity: 16 * 1024)
        var total = 0
        for _ in 0..<rounds {
            for piece in pieces {
                piece.withReadableSpan { converter.convert($0, into: &output) }
                total += output.readableBytes
                output.clear()
            }
        }
        converter.finish(into: &output)
        #expect(total + output.readableBytes == rounds * 1000 * convertedCount)
        #expect(output.capacity == 16 * 1024)
    }

    /// Text longer than the converter's buffer, moved so that every part of a character, or of a
    /// shift sequence, falls on the buffer's end.
    @Test(arguments: [
        ("shift_jis", [0x82, 0xA0, 0x41], "\u{3042}A"),
        ("iso-2022-jp", [0x1B, 0x24, 0x42, 0x24, 0x22, 0x24, 0x22, 0x1B, 0x28, 0x42, 0x41], "\u{3042}\u{3042}A"),
        ("iso-2022-jp", [0x41, 0xFF, 0x1B, 0x24, 0x42, 0x24, 0x22, 0x1B, 0x28, 0x42], "A\u{FFFD}\u{3042}"),
        ("hz-gb-2312", [0x7E, 0x7B, 0x56, 0x50, 0x7E, 0x7D, 0x41], "\u{4E2D}A"),
        ("gb18030", [0x81, 0x30, 0x84, 0x36, 0x41], "\u{A5}A"),
        ("iso-2022-kr", [0x0E, 0x30, 0x21, 0x30, 0x21, 0x0F, 0x41], "\u{AC00}\u{AC00}A"),
        ("utf-16be", [0x00, 0x41, 0xD8, 0x3D, 0xDE, 0x00], "A\u{1F600}"),
        ("utf-32be", [0x00, 0x00, 0x00, 0x41], "A"),
        ("euc-kr", [0xB0, 0xA1, 0xFF, 0x41], "\u{AC00}\u{FFFD}A"),
        ("utf-7", Array("+MEIwQg-A".utf8), "\u{3042}\u{3042}A"),
    ] as [(String, [UInt8], String)])
    func charactersAcrossTheBufferSurvive(name: String, unit: [UInt8], text: String) {
        let repeats = 10_000 / unit.count
        // The wide sets move by whole letters, and ISO-2022-KR starts with its announcement.
        let letter: [UInt8] = name == "utf-16be" ? [0, 0x41] : name == "utf-32be" ? [0, 0, 0, 0x41] : [0x41]
        let start: [UInt8] = name == "iso-2022-kr" ? [0x1B, 0x24, 0x29, 0x43] : []
        for shift in 0..<unit.count {
            let input = start + (0..<shift).flatMap { _ in letter } + (0..<repeats).flatMap { _ in unit }
            let expected = String(repeating: "A", count: shift) + String(repeating: text, count: repeats)
            #expect(Self.convert([input[...]], from: Self.charset(name)).text == expected, "\(name) moved by \(shift)")
            let pieces = stride(from: 0, to: input.count, by: 7).map { input[$0..<min($0 + 7, input.count)] }
            #expect(Self.convert(pieces, from: Self.charset(name)).text == expected, "\(name) moved by \(shift)")
        }
    }

    /// One call with more than the converter's own buffers hold.
    @Test(arguments: ["koi8-r", "windows-1251", "utf-8", "x-unknown"])
    func largePieceIsConvertedWhole(name: String) {
        let input = [UInt8](repeating: 0x41, count: 100_003)
        #expect(Self.convert([input[...]], from: Self.charset(name)).bytes == input)
    }
}

/// SplitMix64, so that a failure can be repeated.
struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}
