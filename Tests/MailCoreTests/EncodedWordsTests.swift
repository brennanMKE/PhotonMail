import HTTPCore
import MailCore
import Testing

@Suite struct EncodedWordsTests {
    static func decode(_ value: [UInt8]) -> (text: String, isGuessed: Bool) {
        var output = ByteBuffer()
        let isGuessed = ByteBuffer(bytes: value).withReadableSpan { EncodedWords.decode($0, into: &output) }
        let bytes = output.withReadableSpan { span in span.indices.map { span[$0] } }
        #expect(!bytes.contains { $0 == 0 || $0 == 0x0A || $0 == 0x0D })
        #expect(String(validating: bytes, as: UTF8.self) != nil)
        return (String(decoding: bytes, as: UTF8.self), isGuessed)
    }

    static func text(_ value: String) -> String { decode(Array(value.utf8)).text }

    static func header(_ text: String) throws -> HeaderBlock {
        var reader = WireReader(limits: .init(lineLength: 998, blockSize: 0))
        let taken = ByteBuffer(bytes: text.utf8).withReadableSpan { reader.append($0) }
        #expect(taken == text.utf8.count)
        var parser = HeaderParser()
        while let line = try reader.nextLine() { if try parser.add(line, from: reader.buffer) { break } }
        return parser.header
    }

    /// The table in RFC 2047 section 8.
    @Test(arguments: [
        ("(=?ISO-8859-1?Q?a?=)", "(a)"),
        ("(=?ISO-8859-1?Q?a?= b)", "(a b)"),
        ("(=?ISO-8859-1?Q?a?= =?ISO-8859-1?Q?b?=)", "(ab)"),
        ("(=?ISO-8859-1?Q?a?=  =?ISO-8859-1?Q?b?=)", "(ab)"),
        ("(=?ISO-8859-1?Q?a_b?=)", "(a b)"),
        ("(=?ISO-8859-1?Q?a?= =?ISO-8859-2?Q?_b?=)", "(a b)"),
    ])
    func rfc2047Table(input: String, text: String) { #expect(Self.text(input) == text) }

    /// The header examples in RFC 2047 section 8, and its folded row.
    @Test func rfc2047Headers() throws {
        let header = try Self.header("""
            From: =?US-ASCII?Q?Keith_Moore?= <moore@cs.utk.edu>\r
            To: =?ISO-8859-1?Q?Keld_J=F8rn_Simonsen?= <keld@dkuug.dk>\r
            CC: =?ISO-8859-1?Q?Andr=E9?= Pirard <PIRARD@vm1.ulg.ac.be>\r
            Subject: =?ISO-8859-1?B?SWYgeW91IGNhbiByZWFkIHRoaXMgeW8=?=\r
             =?ISO-8859-2?B?dSB1bmRlcnN0YW5kIHRoZSBleGFtcGxlLg==?=\r
            From: =?ISO-8859-1?Q?Olle_J=E4rnefors?= <ojarnef@admin.kth.se>\r
            From: =?ISO-8859-1?Q?Patrik_F=E4ltstr=F6m?= <paf@nada.kth.se>\r
            From: Nathaniel Borenstein <nsb@thumper.bellcore.com>\r
             (=?iso-8859-8?b?7eXs+SDv4SDp7Oj08A==?=)\r
            Comments: (=?ISO-8859-1?Q?a?=\r
                 =?ISO-8859-1?Q?b?=)\r
            \r

            """)
        #expect(header.fields.map { header.decodedText(of: $0) } == [
            "Keith Moore <moore@cs.utk.edu>",
            "Keld J\u{F8}rn Simonsen <keld@dkuug.dk>",
            "Andr\u{E9} Pirard <PIRARD@vm1.ulg.ac.be>",
            "If you can read this you understand the example.",
            "Olle J\u{E4}rnefors <ojarnef@admin.kth.se>",
            "Patrik F\u{E4}ltstr\u{F6}m <paf@nada.kth.se>",
            "Nathaniel Borenstein <nsb@thumper.bellcore.com> "
                + "(\u{5DD}\u{5D5}\u{5DC}\u{5E9} \u{5DF}\u{5D1} \u{5D9}\u{5DC}\u{5D8}\u{5E4}\u{5E0})",
            "(ab)",
        ])
    }

    @Test(arguments: [
        ("", ""), ("plain  text ", "plain  text "), (" =?utf-8?q?a?= ", " a "),
        ("=?UTF-8?q?caf=c3=A9?=", "caf\u{E9}"), ("=?utf-8?b?Y2Fmw6k=?=", "caf\u{E9}"),
        ("=?utf-8*fr?Q?caf=C3=A9?=", "caf\u{E9}"),
        // Common, though RFC 2047 doesn't allow them.
        ("=?utf-8?B?Y2Fmw6k?=", "caf\u{E9}"), ("=?utf-8?Q??= x", " x"), ("\"=?utf-8?Q?a?=\"", "\"a\""),
        ("Re:=?utf-8?Q?a?=", "Re:a"), ("=?utf-8?Q?a?==?utf-8?Q?b?=", "ab"),
        ("=?utf-8?Q?" + String(repeating: "a", count: 500) + "?=", String(repeating: "a", count: 500)),
        // UTF-8 outside encoded words, RFC 6532.
        ("caf\u{E9} =?utf-8?Q?=C3=A9?=", "caf\u{E9} \u{E9}"),
        ("=?iso-2022-jp?B?GyRCJCIbKEI=?= =?iso-2022-jp?B?GyRCJCIbKEI=?=", "\u{3042}\u{3042}"),
        // Decoded once only.
        ("=?utf-8?Q?=3D=3Futf-8=3FQ=3Fa=3F=3D?=", "=?utf-8?Q?a?="),
    ])
    func decodes(input: String, text: String) { #expect(Self.text(input) == text) }

    /// A character split between words, also when encoding, spelling or spacing differ.
    @Test(arguments: [
        "=?utf-8?Q?=E2=82?= =?utf-8?Q?=AC?=", "=?utf-8?B?4oI=?= \t =?UTF8?Q?=AC?=",
        "=?utf-8?Q?=E2?= =?utf-8?Q?=82?= =?utf-8?B?rA==?=", "=?utf-8?Q?=E2=82?= =?utf-8?Q??= =?utf-8?Q?=AC?=",
    ])
    func joinsSplitCharacters(input: String) { #expect(Self.text(input) == "\u{20AC}") }

    @Test func doesNotJoinAcrossTextOrCharsets() {
        #expect(Self.text("=?utf-8?Q?=E2=82?= x =?utf-8?Q?=AC?=") == "\u{FFFD} x \u{FFFD}")
        #expect(Self.text("=?utf-8?Q?=E2=82?= =?iso-8859-15?Q?=A4?=") == "\u{FFFD}\u{20AC}")
        #expect(Self.text("=?euc-jp?Q?=A4?= =?euc-jp?Q?=A2?=") == "\u{3042}")
    }

    @Test(arguments: [
        "=?", "=?utf-8", "=?utf-8?", "=?utf-8?Q", "=?utf-8?Q?", "=?utf-8?Q?a", "=?utf-8?Q?a?", "=?utf-8?Q?a? =",
        "=??Q?a?=", "=?*en?Q?a?=", "=?utf-8?X?a?=", "=?utf-8?QQ?a?=", "=?utf-8?Q?a b?=", "=?utf-8?Q?a?b?=", "=?ut f?Q?a?=",
        "=?utf-8?Q?=?=", "=?utf-8?Q?=4?=", "=?utf-8?Q?=zz?=",
        "=?utf-8?B?!!!!?=", "=?utf-8?B?YWJjZ?=", "=?utf-8?B?YQ==YQ==?=", "=?utf-8?B?=?=",
        "a=?utf-8?Q?a?=", "=?utf-8?Q?a?=b",
    ])
    func malformedWordsStay(input: String) {
        #expect(Self.text(input) == input)
        #expect(Self.text("=?utf-8?Q?=C3=A9?= " + input + " =?utf-8?Q?=C3=A9?=") == "\u{E9} " + input + " \u{E9}")
    }

    @Test func lineBreaksAndNULCannotAppear() {
        #expect(Self.text("=?utf-8?Q?a=0D=0ABcc:_x=00?=") == "a\u{FFFD}\u{FFFD}Bcc: x\u{FFFD}")
        #expect(Self.text("=?utf-8?B?DQoA?=") == "\u{FFFD}\u{FFFD}\u{FFFD}")
        #expect(Self.text("=?koi8-r?Q?=0D=0A=00?=") == "\u{FFFD}\u{FFFD}\u{FFFD}")
        #expect(Self.text("=?x-unknown?Q?=0D=0A=00?=") == "\u{FFFD}\u{FFFD}\u{FFFD}")
        #expect(Self.text("=?utf-16be?B?AA0ACgAA?=") == "\u{FFFD}\u{FFFD}\u{FFFD}")
        #expect(Self.text("a\rb\nc\0") == "a\u{FFFD}b\u{FFFD}c\u{FFFD}")
    }

    @Test func invalidTextIsReplaced() {
        #expect(Self.text("=?utf-8?Q?=C0=8A=ED=A0=80?=") == String(repeating: "\u{FFFD}", count: 5))
        #expect(Self.decode([0x61, 0xE9, 0x62]).text == "a\u{FFFD}b")
        #expect(Self.text("=?us-ascii?Q?=E9?=") == "\u{FFFD}")
    }

    @Test func unknownCharsetIsReported() {
        let guessed = Self.decode(Array("=?x-unknown?Q?caf=E9?= =?utf-8?Q?a?=".utf8))
        #expect(guessed.text == "caf\u{E9}a")
        #expect(guessed.isGuessed)
        #expect(!Self.decode(Array("=?koi8-r?Q?=C1?=".utf8)).isGuessed)
    }

    /// Opening a system character set may read files, so one header can't ask for it endlessly.
    @Test func systemCharsetsAreLimited() {
        let words = (0..<EncodedWords.maximumSystemCharsets + 1).map { "=?iso-8859-\($0 % 2 == 0 ? 2 : 5)?Q?a?=" }
        let letters = String(repeating: "a", count: EncodedWords.maximumSystemCharsets)
        #expect(Self.text(words.joined(separator: " ")) == letters + " " + words.last!)
        // Repeating one character set costs nothing.
        #expect(Self.text(Array(repeating: words[0], count: 1000).joined(separator: " ")) == String(repeating: "a", count: 1000))
    }

    /// 256 KiB of the worst beginnings. Quadratic work would take minutes.
    @Test(.timeLimit(.minutes(1)), arguments: ["=?", "=?a", "=?a?Q?", "=?a?Q?x", "=?utf-8?B?!?=", "=?utf-8?Q?a?=b", "=?a?Q?a?= "])
    func searchTakesLinearTime(unit: String) {
        _ = Self.text(String(repeating: unit, count: (256 << 10) / unit.utf8.count))
        _ = Self.text(unit + String(repeating: "x", count: 256 << 10))
    }

    /// Words that stay as written, because too many character sets came before, are each next to the
    /// same long white space. It was searched again for every one of them.
    @Test(.timeLimit(.minutes(1))) func wordsAfterTheCharsetLimitTakeLinearTime() {
        let allowed = (0..<EncodedWords.maximumSystemCharsets).map { "=?x\($0)?Q?a?=" }.joined(separator: " ")
        let spaces = String(repeating: " ", count: 64 << 10)
        let refused = String(repeating: "=?y?Q?a?=", count: (64 << 10) / 9)
        let text = Self.text(allowed + spaces + refused)
        #expect(text == String(repeating: "a", count: EncodedWords.maximumSystemCharsets) + spaces + refused)
    }

    @Test func randomBytesAreSafe() {
        var random = SeededGenerator(state: 2047)
        let parts = ["=?", "?=", "?Q?", "?B?", "utf-8", "koi8-r", "=", "?", " ", "=0A", "YQ==", "\r\n", "\0", "\u{E9}"].map { Array($0.utf8) }
        for _ in 0..<2000 {
            _ = Self.decode((0..<20).flatMap { _ in
                Int.random(in: 0..<8, using: &random) == 0 ? [UInt8.random(in: 0...255, using: &random)] : parts.randomElement(using: &random)!
            })
        }
    }
}
