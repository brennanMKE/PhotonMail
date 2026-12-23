import HTTPCore
import MailCore
import Testing

@Suite struct AddressListTests {
    static func parse(_ text: String, limits: AddressList.Limits = .init()) -> AddressList {
        parse(Array(text.utf8), limits: limits)
    }

    static func parse(_ bytes: [UInt8], limits: AddressList.Limits = .init()) -> AddressList {
        ByteBuffer(bytes: bytes).withReadableSpan { AddressList(parsing: $0, limits: limits) }
    }

    /// Mailboxes as `name|address`, groups as `name:[…]`.
    static func summary(_ list: AddressList) -> [String] {
        func text(_ mailbox: Mailbox) -> String {
            (mailbox.name.map { String(decoding: $0, as: UTF8.self) + "|" } ?? "") + mailbox.address.description
        }
        return list.items.map { item in
            switch item {
            case .mailbox(let mailbox): text(mailbox)
            case .group(let name, let members): String(decoding: name, as: UTF8.self) + ":" + members.map(text).description
            }
        }
    }

    static let ordinary: [(String, [String])] = [
        ("a@example.com", ["a@example.com"]),
        ("<a@example.com>", ["a@example.com"]),
        ("Ann Lee <ann@example.com>", ["Ann Lee|ann@example.com"]),
        ("\"Lee, Ann\" <ann@example.com>", ["Lee, Ann|ann@example.com"]),
        ("\"A \\\"B\\\" C\" <a@example.com>", ["A \"B\" C|a@example.com"]),
        ("John Q. Public <j@example.com>", ["John Q. Public|j@example.com"]),
        ("a@example.com, b@example.org", ["a@example.com", "b@example.org"]),
        (", a@example.com,, b@example.com ,", ["a@example.com", "b@example.com"]),
        ("a@example.com (Ann (the first))", ["a@example.com"]),
        ("(hello) Ann (x) <a@example.com> (y)", ["Ann|a@example.com"]),
        ("first.last+tag@Mail.Example.COM", ["first.last+tag@mail.example.com"]),
        ("\"ann\"@example.com", ["ann@example.com"]),
        ("a@[192.0.2.1]", ["a@[192.0.2.1]"]), ("a@[IPv6:2001:DB8::1]", ["a@[ipv6:2001:db8::1]"]),
        ("Friends: a@example.com, Bob <b@example.com>;", ["Friends:[\"a@example.com\", \"Bob|b@example.com\"]"]),
        ("undisclosed-recipients:;", ["undisclosed-recipients:[]"]),
        ("A:a@example.com;, b@example.com", ["A:[\"a@example.com\"]", "b@example.com"]),
        ("J\u{F6}rg <j\u{F6}rg@b\u{FC}cher.example>", ["J\u{F6}rg|j\u{F6}rg@b\u{FC}cher.example"]),
        ("=?utf-8?Q?J=C3=B6rg?= <j@example.com>", ["=?utf-8?Q?J=C3=B6rg?=|j@example.com"]),
        ("", []), ("  ", []),
    ]

    @Test(arguments: ordinary)
    func readsOrdinaryLists(input: String, expected: [String]) {
        let list = Self.parse(input)
        #expect(Self.summary(list) == expected)
        #expect(list.doubts.isEmpty)
    }

    static let doubtful: [(String, [String], AddressList.Doubts)] = [
        // An address in the display name.
        ("boss@example.com <eve@example.net>", ["boss@example.com|eve@example.net"], AddressList.Doubts.addressInName),
        ("<boss@example.com> <eve@example.net>", ["boss@example.com"], .syntax),
        ("<boss@example.com>eve@example.net", ["boss@example.com"], .syntax),
        // Two at signs.
        ("a@b.example@c.example", [], .syntax), ("<a@b.example@c.example>", [], .syntax),
        // Comments and spaces inside an address.
        ("eve(@example.com)@example.net", ["eve@example.net"], .obsoleteForm),
        ("a@example.com(.example.net)", ["a@example.com"], []),
        ("a@(x)example.com", ["a@example.com"], .obsoleteForm),
        ("a @example.com", ["a@example.com"], .obsoleteForm), ("a@example .com", ["a@example.com"], .obsoleteForm),
        // Quoted local parts.
        ("\"a@example.com\"@example.net", ["\"a@example.com\"@example.net"], .unusualLocalPart),
        ("\"a b\"@example.net", ["\"a b\"@example.net"], .unusualLocalPart),
        ("\"a>, <b@example.com\"@example.net", ["\"a>, <b@example.com\"@example.net"], .unusualLocalPart),
        // An unquoted comma in a name.
        ("Lee, Ann <ann@example.com>", ["Ann|ann@example.com"], .syntax),
        // Obsolete routes.
        ("<@relay.example,@b.example:a@example.com>", ["a@example.com"], .obsoleteForm),
        // Control characters.
        ("a\0@example.com", [], [.invalidCharacters, .syntax]),
        ("\"x\r\ny\" <a@example.com>", ["x\r\ny|a@example.com"], .invalidCharacters),
        // Not addresses.
        ("Ann", [], .syntax), ("a@", [], .syntax), ("@example.com", [], .syntax), ("<>", [], .syntax),
        ("a..b@example.com", [], .syntax), (".a@example.com", [], .syntax), ("a@example..com", [], .syntax),
        ("a@example.com.", [], .syntax), ("a b@example.com", [], .syntax), ("\"\"@example.com", [], .syntax),
        ("a@exa$mple.com", [], .syntax), ("a@\"example.com\"", [], .syntax), ("a@[1.2.3.4].com", [], .syntax),
        // Not closed.
        ("<a@example.com", [], .syntax), ("\"Ann <a@example.com>", [], .syntax), ("a@example.com (Ann", ["a@example.com"], .syntax),
        ("a@[1.2.3.4", ["a@[1.2.3.4"], .syntax),
        // Groups.
        ("A: a@example.com", ["A:[\"a@example.com\"]"], .syntax), ("A: B: a@example.com;;", ["A:[]"], .syntax),
        ("a@example.com;", ["a@example.com"], .syntax), ("A:; b@example.com", ["A:[]", "b@example.com"], .syntax),
        ("a@b.example: c@example.com;", [], .syntax),
        // A bad item doesn't hide the good ones.
        ("a@example.com, ???@, b@example.com", ["a@example.com", "b@example.com"], .syntax),
    ]

    @Test(arguments: doubtful)
    func reportsDoubtfulLists(input: String, expected: [String], doubts: AddressList.Doubts) {
        let list = Self.parse(input)
        #expect(Self.summary(list) == expected)
        #expect(list.doubts == doubts)
    }

    @Test func lineBreakNeverStartsAnotherAddressUnnoticed() {
        let list = Self.parse("a@example.com\r\nBcc: b@example.com")
        #expect(list.doubts.contains(.invalidCharacters))
        #expect(!Self.summary(list).contains { $0.hasSuffix("b@example.com") })
    }

    @Test func invalidUTF8IsDoubtful() {
        #expect(Self.parse(Array("a\u{E9}@example.com".utf8)).doubts.isEmpty)
        #expect(Self.parse([0x61, 0xFF] + Array("@example.com".utf8)).doubts == .invalidCharacters)
    }

    /// An encoded word is only text here, whatever it decodes to.
    @Test func encodedWordNeverMakesAnAddress() {
        // Decodes to: a@example.com
        let list = Self.parse("=?utf-8?B?YUBleGFtcGxlLmNvbQ==?=")
        #expect(list.mailboxes.isEmpty)
        #expect(list.doubts == .syntax)
        #expect(Self.parse("=?utf-8?Q?boss@example.com?= <eve@example.net>").doubts == .addressInName)
    }

    @Test func quotedNameWithAnAddressIsReported() {
        let list = Self.parse("\"boss@example.com\" <eve@example.net>, Ann <a@example.com>")
        #expect(list.doubts.isEmpty)
        #expect(list.mailboxes.map(\.nameLooksLikeAddress) == [true, false])
    }

    @Test func onlyTheDomainIgnoresCase() {
        func address(_ text: String) -> EmailAddress { Self.parse(text).mailboxes[0].address }
        #expect(address("a@EXAMPLE.com") == address("a@example.COM"))
        #expect(address("A@example.com") != address("a@example.com"))
        #expect(address("\"a\"@example.com") == address("a@example.com"))
    }

    @Test func limitsAreExact() {
        let three = "a@example.com,b@example.com,c@example.com"
        #expect(Self.parse(three, limits: .init(bytes: three.utf8.count, mailboxes: 3)).doubts.isEmpty)
        #expect(Self.parse(three, limits: .init(bytes: three.utf8.count - 1)) == Self.parse("a", limits: .init(bytes: 0)))
        let two = Self.parse(three, limits: .init(mailboxes: 2))
        #expect(two.doubts == .overLimit && two.mailboxes.count == 2)
        #expect(Self.parse("G:a@example.com,b@example.com;", limits: .init(mailboxes: 1)).doubts.contains(.overLimit))

        #expect(Self.parse("a@example.com ((x))", limits: .init(commentDepth: 2)).doubts.isEmpty)
        #expect(Self.parse("a@example.com ((x))", limits: .init(commentDepth: 1)).doubts == .overLimit)

        let domain = "@example.com"
        #expect(Self.parse(String(repeating: "a", count: 253 - 11) + domain).mailboxes.count == 1)
        #expect(Self.parse(String(repeating: "a", count: 254 - 11) + domain).doubts == .syntax)
    }

    @Test func parsesAFoldedField() throws {
        var reader = WireReader(limits: .init(lineLength: 100, blockSize: 0))
        var parser = HeaderParser()
        _ = ByteBuffer("To: Ann\r\n <a@example.com>,\r\n\tb@example.com\r\n").withReadableSpan { reader.append($0) }
        while let line = try reader.nextLine() { _ = try parser.add(line, from: reader.buffer) }
        let field = try #require(parser.header.first(named: "to"))
        let list = AddressList(parsing: field, in: parser.header)
        #expect(Self.summary(list) == ["Ann|a@example.com", "b@example.com"])
        #expect(list.doubts.isEmpty)
    }

    /// Hostile input of the largest size takes time in step with its length.
    @Test(.timeLimit(.minutes(1)), arguments: ["(", "\"", "<", ",", "a ", "a.", "@", "a:", ";", "\\", "a@b,", "<a@b", "[", "()"])
    func repeatedInputIsHandled(unit: String) {
        let list = Self.parse(String(repeating: unit, count: 65536 / unit.utf8.count))
        #expect(unit == "," || unit == "()" || !list.doubts.isEmpty)
    }
}
