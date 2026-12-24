import HTTPCore
import IMAP
import MailTransport
import Testing

/// Reads a command the way a server does, and shares no code with the encoder.
private struct SentCommand: Equatable {
    /// The words outside strings, with `$` for each string.
    var skeleton = ""
    var strings: [String] = []

    /// `nil` if the bytes aren't exactly one command.
    init?(_ pieces: [ByteBuffer]) {
        for (index, piece) in pieces.enumerated() {
            let text = piece.readableView.string(in: piece)
            // All but the last piece end where the server has to answer.
            guard index == pieces.count - 1 || text.hasSuffix("}\r\n") || text.hasSuffix("PLAIN\r\n") else { return nil }
        }
        let bytes = pieces.flatMap { piece in piece.withReadableSpan { span in span.indices.map { span[$0] } } }
        var index = 0
        while index < bytes.count {
            switch bytes[index] {
            case 0x22:
                var string: [UInt8] = []
                index += 1
                while bytes[index] != 0x22 {
                    if bytes[index] == 0x5C { index += 1 }
                    guard bytes[index] != 0x0D, bytes[index] != 0x0A else { return nil }
                    string.append(bytes[index])
                    index += 1
                }
                index += 1
                strings.append(String(decoding: string, as: UTF8.self))
                skeleton += "$"
            case 0x7B:
                guard let end = bytes[index...].firstIndex(of: 0x7D) else { return nil }
                let digits = String(decoding: bytes[(index + 1)..<end], as: UTF8.self).filter { $0 != "+" }
                guard let size = Int(digits), bytes[(end + 1)...].starts(with: [0x0D, 0x0A]) else { return nil }
                index = end + 3 + size
                strings.append(String(decoding: bytes[(end + 3)..<index], as: UTF8.self))
                skeleton += "$"
            case 0x0D:
                guard index == bytes.count - 2, bytes[index + 1] == 0x0A else { return nil }
                return
            case 0x0A, 0:
                return nil
            default:
                skeleton.append(Character(UnicodeScalar(bytes[index])))
                index += 1
            }
        }
        return nil
    }
}

@Suite struct CommandTests {
    static func text(_ command: Command, _ encoder: CommandEncoder = CommandEncoder()) -> [String] {
        encoder.encode(command, number: 7).pieces.map { $0.readableView.string(in: $0) }
    }

    static let credentials = try! Credentials(user: "ann@example.com", password: #"p"a\ss"#)

    // MARK: Read-only

    /// One of each command. Adding a case to `Command` breaks this function, so that nobody adds one
    /// without looking at the test below.
    static func examples() throws -> [Command] {
        let folder = try FolderName("Work", encoding: .modifiedUTF7)
        let all: [Command] = [
            .capability, .noop, .logout, .login(credentials), .authenticate(credentials), .enableUTF8, .list, .status(folder), .examine(folder),
            .unselect, .search(try SearchQuery([.unseen])), .fetch(try UIDSet([1...2]), [.flags, .section(.wholeMessage)], uidValidity: 1), .idle,
        ]
        var kinds: Set<Int> = []
        for command in all {
            switch command {
            case .capability: kinds.insert(0)
            case .noop: kinds.insert(1)
            case .logout: kinds.insert(2)
            case .login: kinds.insert(3)
            case .authenticate: kinds.insert(4)
            case .enableUTF8: kinds.insert(5)
            case .list: kinds.insert(6)
            case .status: kinds.insert(7)
            case .examine: kinds.insert(8)
            case .unselect: kinds.insert(9)
            case .search: kinds.insert(10)
            case .fetch: kinds.insert(11)
            case .idle: kinds.insert(12)
            }
        }
        #expect(kinds.count == 13)
        return all
    }

    /// Milestone M2: no command that changes the mailbox can be sent.
    @Test func noCommandChangesTheMailbox() throws {
        let allowed: Set<String> = [
            "CAPABILITY", "NOOP", "LOGOUT", "LOGIN", "AUTHENTICATE", "ENABLE", "LIST", "STATUS", "EXAMINE", "UNSELECT", "UID SEARCH", "UID FETCH", "IDLE",
        ]
        for command in try Self.examples() {
            let text = Self.text(command).joined()
            let words = text.split(whereSeparator: \.isWhitespace)
            #expect(words[0] == "A7")
            let name = words[1] == "UID" ? "UID \(words[2])" : String(words[1])
            #expect(allowed.contains(name))
            if command == .idle { #expect(Self.text(command) == ["A7 IDLE\r\n", "DONE\r\n"]) }
            // `BODY[` marks a message as read, and `BODY.PEEK[` doesn't.
            #expect(!text.contains("BODY["))
            #expect(!text.contains("RFC822 ") && !text.contains("RFC822.TEXT"))
        }
    }

    // MARK: Injection

    static let hostile = [
        "a\r\nA8 DELETE INBOX", "a\nb", "a\0b", #"" (\Deleted) ""#, #"\"#, #"\""#, "{5}", "{5}\u{0B}x", "é", "日本", "a) (b", "*", "%",
        String(repeating: "x", count: 499) + "\"", "\u{7F}", "\t",
    ]

    /// Whatever the text, the server sees one command, the same one, with that text as a string.
    @Test func textCannotAddToACommand() throws {
        var encoders = [CommandEncoder(), CommandEncoder(), CommandEncoder(), CommandEncoder()]
        encoders[1].hasShortLiterals = true
        encoders[2].isUTF8 = true
        (encoders[3].hasShortLiterals, encoders[3].isUTF8, encoders[3].hasExtendedSearch) = (true, true, true)
        for text in Self.hostile {
            let hasBreak = text.utf8.contains { $0 == 0 || $0 == 10 || $0 == 13 }
            if hasBreak {
                #expect(throws: CommandValueError.lineBreakOrNUL) { try SearchQuery([.from(text)]) }
                #expect(throws: CommandValueError.lineBreakOrNUL) { try FolderName(text, encoding: .utf8) }
                #expect(throws: CommandValueError.lineBreakOrNUL) { try FolderName(text, encoding: .modifiedUTF7) }
                #expect(throws: CommandValueError.lineBreakOrNUL) { try Credentials(user: "ann", password: text) }
                continue
            }
            for encoder in encoders {
                let search = SentCommand(encoder.encode(.search(try SearchQuery([.from(text), .not(.subject(text))])), number: 1).pieces)
                #expect(search?.strings == [text, text])
                #expect(search?.skeleton.hasSuffix(" FROM $ NOT SUBJECT $") == true)
                let login = SentCommand(encoder.encode(.login(try Credentials(user: text, password: text)), number: 1).pieces)
                #expect(login?.strings == [text, text])
                #expect(login?.skeleton == "A1 LOGIN $ $")
                let folder = SentCommand(encoder.encode(.examine(try FolderName(text, encoding: .utf8)), number: 1).pieces)
                #expect(folder?.strings == [text])
                #expect(folder?.skeleton == "A1 EXAMINE $")
            }
        }
        for name in ["", "To)", "A B", "X\r\nY", "é", "{3}"] {
            #expect(throws: CommandValueError.self) { try SectionName.fields([name]) }
            #expect(throws: CommandValueError.self) { try SearchQuery([.header(name: name, contains: "x")]) }
        }
    }

    // MARK: The bytes

    @Test func searches() throws {
        let query = try SearchQuery([
            .or(.from("ann"), .and([.to("bob"), .unseen])), .since(.init(year: 2026, month: 2, day: 28)), .larger(than: 10),
            .uids(UIDSet([1...3, 9...9])), .header(name: "List-Id", contains: "x"),
        ])
        #expect(Self.text(.search(query)) == [
            #"A7 UID SEARCH OR FROM "ann" (TO "bob" UNSEEN) SINCE 28-Feb-2026 LARGER 10 UID 1:3,9 HEADER List-Id "x""# + "\r\n"
        ])
        var encoder = CommandEncoder()
        encoder.hasExtendedSearch = true
        #expect(Self.text(.search(try SearchQuery([])), encoder) == ["A7 UID SEARCH RETURN (COUNT ALL) ALL\r\n"])
        // Each literal waits for the server.
        let umlaut = try SearchQuery([.subject("ü"), .seen])
        #expect(Self.text(.search(umlaut)) == ["A7 UID SEARCH CHARSET UTF-8 SUBJECT {2}\r\n", "ü SEEN\r\n"])
        encoder = CommandEncoder()
        encoder.hasShortLiterals = true
        #expect(Self.text(.search(umlaut), encoder) == ["A7 UID SEARCH CHARSET UTF-8 SUBJECT {2+}\r\nü SEEN\r\n"])
        encoder.isUTF8 = true
        #expect(Self.text(.search(umlaut), encoder) == ["A7 UID SEARCH SUBJECT \"ü\" SEEN\r\n"])
    }

    @Test func fetches() throws {
        let items: [FetchItem] = [
            .flags, .internalDate, .size, .envelope, .structure, .section(try .part([2, 1]), range: 100..<300), .section(try .partHeader([2])),
            .section(.header), .section(try .fields(["From", "List-Id"])), .section(try .attachedHeader([3])), .section(.body, range: 5..<5),
        ]
        #expect(Self.text(.fetch(try UIDSet([UInt32(7), 5, 6, 6, 20]), items, uidValidity: 1)) == [
            "A7 UID FETCH 5:7,20 (UID FLAGS INTERNALDATE RFC822.SIZE ENVELOPE BODYSTRUCTURE BODY.PEEK[2.1]<100.200> BODY.PEEK[2.MIME] "
                + "BODY.PEEK[HEADER] BODY.PEEK[HEADER.FIELDS (From List-Id)] BODY.PEEK[3.HEADER] BODY.PEEK[TEXT]<5.1>)\r\n"
        ])
    }

    @Test func logins() {
        #expect(Self.text(.login(Self.credentials)) == [#"A7 LOGIN "ann@example.com" "p\"a\\ss""# + "\r\n"])
        // From `printf '\0ann@example.com\0p"a\\ss' | base64`.
        let encoded = "AGFubkBleGFtcGxlLmNvbQBwImFcc3M=\r\n"
        #expect(Self.text(.authenticate(Self.credentials)) == ["A7 AUTHENTICATE PLAIN\r\n", encoded])
        var encoder = CommandEncoder()
        encoder.hasInitialResponse = true
        #expect(Self.text(.authenticate(Self.credentials), encoder) == ["A7 AUTHENTICATE PLAIN " + encoded])
    }

    /// Neither printing nor dumping a command shows the password or the user.
    @Test func credentialsAreNeverShown() {
        let encoded = CommandEncoder().encode(.login(Self.credentials), number: 1)
        var dumped = ""
        dump(Command.login(Self.credentials), to: &dumped)
        dump(encoded, to: &dumped)
        for text in [dumped, "\(Command.authenticate(Self.credentials))", String(reflecting: Self.credentials), "\(encoded)", String(reflecting: encoded)] {
            #expect(!text.contains("ann") && !text.contains(#"p"a"#) && !text.contains("ss\""))
        }
    }

    // MARK: Folder names

    static let names: [(String, String)] = [
        ("INBOX", "INBOX"), ("Sent & done", "Sent &- done"), ("Entwürfe", "Entw&APw-rfe"), ("台北", "&U,BTFw-"), ("日本語", "&ZeVnLIqe-"),
        ("😀", "&2D3eAA-"), ("a\tb", "a&AAk-b"), ("~peter/mail/台北/日本語", "~peter/mail/&U,BTFw-/&ZeVnLIqe-"),
    ]

    @Test(arguments: names) func folderNames(_ text: String, _ wire: String) throws {
        let name = try FolderName(text, encoding: .modifiedUTF7)
        #expect(Self.text(.examine(name)) == ["A7 EXAMINE \"\(wire)\"\r\n"])
        let buffer = ByteBuffer(bytes: wire.utf8)
        let received = try FolderName(buffer.readableView, in: buffer, encoding: .modifiedUTF7)
        #expect(received == name)
        #expect(received.text == text)
    }

    @Test func inboxHasNoCase() throws {
        #expect(try FolderName("inbox", encoding: .utf8) == FolderName("INBOX", encoding: .modifiedUTF7))
        #expect(try FolderName("Inbox2", encoding: .utf8).text == "Inbox2")
    }

    /// `&AGE-` would decode to `a`, so the folder could pass for another one.
    @Test func improperNamesHaveNoText() throws {
        for wire in ["&AGE-", "&", "&U", "&U,BTFw", "&!!-", "&2D0-", "a\u{1}", "&U,BTFx-", "&U,A-&UxA-"] {
            let buffer = ByteBuffer(bytes: wire.utf8)
            let name = try FolderName(buffer.readableView, in: buffer, encoding: .modifiedUTF7)
            #expect(name.text == nil, "\(wire)")
        }
        let invalid = ByteBuffer(bytes: [0x61, 0xFF])
        #expect(try FolderName(invalid.readableView, in: invalid, encoding: .utf8).text == nil)
    }

    // MARK: Limits

    @Test func limitsHold() throws {
        #expect(throws: CommandValueError.tooLong(limit: 500)) { try SearchQuery([.from(String(repeating: "x", count: 501))]) }
        #expect(throws: CommandValueError.empty) { try SearchQuery([.from("")]) }
        #expect(throws: CommandValueError.empty) { try SearchQuery([.and([])]) }
        #expect(throws: CommandValueError.tooMany(limit: 100)) { try SearchQuery(Array(repeating: .seen, count: 101)) }
        var deep = SearchQuery.Key.seen
        for _ in 0..<10 { deep = .not(deep) }
        #expect(throws: CommandValueError.tooDeep(limit: 10)) { try SearchQuery([deep]) }
        #expect(throws: CommandValueError.empty) { try UIDSet([UInt32]()) }
        #expect(throws: CommandValueError.malformed) { try UIDSet([0...3]) }
        #expect(throws: CommandValueError.tooMany(limit: 1000)) { try UIDSet((1...1001).map { UInt32($0 * 2) }) }
        #expect(try UIDSet([UInt32.max, 1, UInt32.max]).ranges == [1...1, UInt32.max...UInt32.max])
        #expect(throws: CommandValueError.malformed) { try SectionName.part([1, 0]) }
        for (year, month, day) in [(2026, 2, 29), (1900, 1, 1), (2026, 13, 1), (2026, 1, 0)] {
            #expect(throws: CommandValueError.malformed) { try SearchQuery.Day(year: year, month: month, day: day) }
        }
        _ = try SearchQuery.Day(year: 2028, month: 2, day: 29)
    }
}
