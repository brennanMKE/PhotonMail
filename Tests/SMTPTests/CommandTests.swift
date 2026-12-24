import HTTPCore
import MailCore
import MailTransport
@testable import SMTP
import Testing

@Suite struct CommandTests {
    static let credentials = try! Credentials(user: "ann@example.com", password: "secret")

    static func address(_ text: String) -> EmailAddress { try! OutgoingMailbox(address: text).address }
    static func envelopeAddress(_ text: String) -> EnvelopeAddress { EnvelopeAddress(address(text))! }
    static func text(_ command: Command) -> [String] { command.pieces.map { $0.readableView.string(in: $0) } }

    /// One of each command. Adding a case to `Command` breaks this function, so that nobody adds one
    /// without looking at the test below.
    static func examples() -> [Command] {
        let ann = envelopeAddress("ann@example.com")
        let all: [Command] = [.hello(.anonymous), .authenticate(credentials), .sender(ann, size: 5, isUTF8: true), .recipient(ann), .data, .quit]
        var kinds: Set<Int> = []
        for command in all {
            switch command {
            case .hello: kinds.insert(0)
            case .authenticate: kinds.insert(1)
            case .sender: kinds.insert(2)
            case .recipient: kinds.insert(3)
            case .data: kinds.insert(4)
            case .quit: kinds.insert(5)
            }
        }
        #expect(kinds.count == 6)
        return all
    }

    /// No command can be formed but these.
    @Test func theseAreAllCommands() {
        #expect(Self.examples().map(Self.text) == [
            ["EHLO [127.0.0.1]\r\n"], ["AUTH PLAIN AGFubkBleGFtcGxlLmNvbQBzZWNyZXQ=\r\n"], ["MAIL FROM:<ann@example.com> SIZE=5 SMTPUTF8\r\n"],
            ["RCPT TO:<ann@example.com>\r\n"], ["DATA\r\n"], ["QUIT\r\n"],
        ])
        #expect(Self.text(.sender(Self.envelopeAddress("ann@example.com"), size: nil, isUTF8: false)) == ["MAIL FROM:<ann@example.com>\r\n"])
    }

    /// RFC 4954 section 4: only a short answer goes on the same line.
    @Test func aLongLoginHasTwoPieces() throws {
        for length in [1, 360, 361, 362, 363, 364, 365, 1000] {
            let password = String(repeating: "p", count: length)
            let command = Command.authenticate(try Credentials(user: "ann@example.com", password: password))
            let pieces = Self.text(command)
            if pieces.count == 1 {
                #expect(pieces[0].utf8.count <= 512)
            } else {
                #expect(pieces[0] == "AUTH PLAIN\r\n")
                #expect(pieces[1].utf8.count + 11 > 512)
            }
            #expect(pieces.count == (length <= 356 ? 1 : 2))
        }
    }

    /// `base64` of the system agrees for each length of the last group.
    @Test(arguments: [("a", "b", "AGEAYg=="), ("a", "bc", "AGEAYmM="), ("a", "bcd", "AGEAYmNk"), ("é", "ü", "AMOpAMO8")])
    func plainResponses(_ user: String, _ password: String, _ expected: String) throws {
        let credentials = try Credentials(user: user, password: password)
        #expect(String(decoding: credentials.plainResponse, as: UTF8.self) == expected)
    }

    // MARK: Addresses

    static let hostile = [
        "a@example.com> SIZE=1", "a@example.com>\r\nRCPT TO:<b@example.com", "a\r\nDATA@example.com", "a\n@example.com", "a\0@example.com",
        #""a b"@example.com"#, #""a>"@example.com"#, #""a\"b"@example.com"#, #""a\ b"@example.com"#, "\"a\r\n b\"@example.com",
        "a@[127.0.0.1> X]", "a@[1.2.3.4] NOTIFY=NEVER", "a@[x-tag:<b>]", "<a@example.com>", "@x.example.com:a@example.com", "a@b@example.com", "a@", "@example.com",
        "a@-example.com", "a@example..com", "a@example_x.com", "a@{x}", "a..b@example.com", ".a@example.com", "a@127.0.0.1", "a@[1.2.3]", "a@[1.2.3.256]",
        "a\u{202E}b@example.com", "a\u{85}b@example.com", "a\u{2028}@example.com", "a@exam\u{200B}ple.com", "a@example.com\u{A0}SIZE=1",
        String(repeating: "a", count: 65) + "@example.com", "a@" + String(repeating: "b", count: 254) + ".com", "a@[IPv6:x> Y]", "a@[IPv6:]",
    ]

    /// What a server may take for more than an address. Shares no code with the check.
    static func isPlain(_ text: String) -> Bool {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!#$%&'*+-/=?^_`{|}~.@[]:")
        return text.unicodeScalars.allSatisfy { $0.isASCII ? allowed.contains(Character($0)) : $0.value > 0xA0 } && text.count { $0 == "@" } == 1
    }

    static func parse(_ text: String) -> [EmailAddress] {
        let list = ByteBuffer(bytes: text.utf8).withReadableSpan { AddressList(parsing: $0) }
        return list.items.compactMap { if case .mailbox(let mailbox) = $0 { mailbox.address } else { nil } }
    }

    /// The parser of received mail makes addresses that no message of ours could have.
    @Test func hostileAddressesAreRefusedOrHarmless() {
        var usable = 0
        for text in Self.hostile {
            #expect(throws: MessageError.self, "\(text)") {
                let mailbox = try OutgoingMailbox(address: text)
                // The writer allows a few that SMTP doesn't.
                if EnvelopeAddress(mailbox.address) == nil { throw MessageError.malformed(.address) }
            }
            for address in Self.parse(text) {
                guard let checked = EnvelopeAddress(address) else { continue }
                usable += 1
                #expect(Self.isPlain(checked.text), "\(text)")
                #expect(Self.text(.recipient(checked)) == ["RCPT TO:<\(checked.text)>\r\n"])
            }
        }
        #expect(usable > 0)
    }

    @Test func randomAddressesAreRefusedOrHarmless() {
        struct Random: RandomNumberGenerator {
            var state: UInt64
            mutating func next() -> UInt64 {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return state ^ (state >> 29)
            }
        }
        var random = Random(state: 36)
        let parts = ["a", "b.c", "@", "@example.com", "\"", "\\", "<", ">", " ", "\r\n", "\r", "\n", "\0", "[", "]", ",", ";", ":", "(", ")", "é", "1.2.3.4", "-", "\u{85}"]
        var usable = 0
        for _ in 0..<20_000 {
            let text = (0..<Int.random(in: 1...7, using: &random)).map { _ in parts.randomElement(using: &random)! }.joined()
            for address in Self.parse(text) {
                guard let checked = EnvelopeAddress(address) else { continue }
                usable += 1
                if !Self.isPlain(checked.text) { Issue.record("\(text.debugDescription) gave \(checked.text.debugDescription)") }
            }
        }
        #expect(usable > 100)
    }

    @Test(arguments: ["ann@example.com", "o'hara+x=y@mail.example.com", "a@[192.0.2.1]", "jürgen@bücher.example"])
    func ordinaryAddressesWork(_ text: String) {
        #expect(EnvelopeAddress(Self.address(text))?.text == text)
        #expect(EnvelopeAddress(Self.address(text))?.needsSMTPUTF8 == text.contains("ü"))
    }

    @Test func envelopesAreChecked() throws {
        let (ann, bob) = (Self.address("ann@example.com"), Self.address("bob@example.com"))
        let quoted = try #require(Self.parse(#""a b"@example.com"#).first)
        #expect(throws: EnvelopeError.badSender) { try Envelope(sender: quoted, recipients: [bob], size: 1) }
        #expect(throws: EnvelopeError.badRecipient(index: 1)) { try Envelope(sender: ann, recipients: [bob, quoted], size: 1) }
        #expect(throws: EnvelopeError.noRecipients) { try Envelope(sender: ann, recipients: [], size: 1) }
        #expect(throws: EnvelopeError.duplicateRecipient(index: 1)) {
            try Envelope(sender: ann, recipients: [bob, Self.address("Bob@EXAMPLE.com")], size: 1)
        }
        #expect(throws: EnvelopeError.badSize) { try Envelope(sender: ann, recipients: [bob], size: 0) }
        let many = (0...1000).map { Self.address("a\($0)@example.com") }
        #expect(throws: EnvelopeError.tooManyRecipients(limit: 1000)) { try Envelope(sender: ann, recipients: many, size: 1) }
    }

    // MARK: Client name

    @Test func clientNames() throws {
        for text in ["localhost", "mail.example.com", "[192.0.2.1]", "[IPv6:2001:db8::1]", "[IPv6:::ffff:192.0.2.1]", "3com.example"] {
            #expect(try ClientName(text).text == text)
        }
        for text in ["a b", "a\r\nDATA", "a\n", "-a", "a-", "a..b", ".", "192.0.2.1", "[192.0.2]", "[192.0.2.1", "[]", "[IPv6:]", "[IPv6:x]", "bücher.example", "a_b", "[1.2.3.4]x"] {
            #expect(throws: CommandValueError.malformed, "\(text)") { try ClientName(text) }
        }
        #expect(throws: CommandValueError.empty) { try ClientName("") }
        #expect(throws: CommandValueError.tooLong(limit: 255)) { try ClientName(String(repeating: "a", count: 256)) }
    }
}
