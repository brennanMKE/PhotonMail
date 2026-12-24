import HTTPCore
import HTTPTestSupport
import IMAP
import MailCore
import MailTestSupport
import Testing

@Suite(.timeLimit(.minutes(1))) struct ReadingTests {
    typealias Step = ScriptedServer.Step

    static let work = SessionTests.work
    static let reference = MessageReference(folder: work, uidValidity: 9, uid: 5)
    static let fields = "From Sender Reply-To To Cc Subject Date Message-ID In-Reply-To References"

    static func literal(_ start: String, _ text: String, _ end: String) -> [Step] {
        let bytes = Array(text.replacing("\n", with: "\r\n").utf8)
        return [.send("\(start) {\(bytes.count)}"), .sendBytes(bytes), .send(end)]
    }

    /// Logs in and runs `body`. With `opened`, the server also expects the folder to be opened.
    static func run<R: Sendable>(
        _ script: [Step], opened: Bool = true, connection: TestConnection = TestConnection(),
        _ body: nonisolated(nonsending) (SessionTests.TestClient) async throws -> R
    ) async throws -> (result: R, commands: [String]) {
        let clock = ManualClock()
        return try await ScriptedServer.run((opened ? SessionTests.open : SessionTests.login) + script, connection: connection, clock: clock) {
            input, output in
            let client = SessionTests.TestClient(input: input, output: output, clock: clock)
            _ = try await client.logIn(SessionTests.credentials)
            return try await body(client)
        }
    }

    // MARK: Folders and searches

    @Test func foldersThatCanBeOpened() async throws {
        let (folders, _) = try await Self.run([
            .expectTagged(#"LIST "" "*""#), .send(#"* LIST () "/" inbox"#), .send(#"* LIST (\Noselect) "/" "[Gmail]""#),
            .send(#"* LIST (\Sent) "/" "[Gmail]/Gesendet &- mehr""#), .send(#"* LIST () "/" "&AGE-""#), .reply("OK"),
        ], opened: false) { try await $0.folders() }
        #expect(folders.map(\.name.text) == ["INBOX", "[Gmail]/Gesendet & mehr"])
        #expect(folders.map(\.use) == [.inbox, .sent])
    }

    @Test func trashAndSpamWinOverOtherUses() async throws {
        let (folders, _) = try await Self.run([
            .expectTagged(#"LIST "" "*""#), .send(#"* LIST (\Archive \Trash) "/" Old"#), .send(#"* LIST (\All \Junk) "/" Spam"#),
            .send(#"* LIST (\Archive) "/" Archive"#), .reply("OK"),
        ], opened: false) { try await $0.folders() }
        #expect(folders.map(\.use) == [.trash, .junk, .archive])
    }

    static let searches: [(String, UInt32?, [UInt32], Bool)] = [
        (#"* ESEARCH (TAG "A3") UID COUNT 5 ALL 1,3:5,9"#, nil, [9, 5, 4], true), (#"* ESEARCH (TAG "A3") UID COUNT 0"#, nil, [], false),
        ("* SEARCH 9 1 5", nil, [9, 5, 1], false), (#"* ESEARCH (TAG "A3") UID ALL 1:4294967295"#, nil, [.max, .max - 1, .max - 2], true),
        // The server ignores the upper limit.
        (#"* ESEARCH (TAG "A3") UID ALL 1:4294967295"#, 3, [2, 1], false),
    ]

    @Test(arguments: searches) func searchPages(_ answer: String, _ before: UInt32?, _ uids: [UInt32], _ hasMore: Bool) async throws {
        let command = "UID SEARCH RETURN (COUNT ALL) UNSEEN" + (before.map { " UID 1:\($0 - 1)" } ?? "")
        let (page, commands) = try await Self.run([.expectTagged(command), .send(answer), .reply("OK")]) {
            try await $0.search([.unseen], in: Self.work, limit: 3, before: before)
        }
        #expect(page.uidValidity == 9)
        #expect(page.uids == uids)
        #expect(page.hasMore == hasMore)
        // Login, open, search.
        #expect(commands.count == 3)
    }

    /// Opens a folder with `count` messages.
    private static func openLarge(_ count: Int) -> [Step] {
        [.expectTagged("EXAMINE \"Work\""), .send("* \(count) EXISTS"), .send("* OK [UIDVALIDITY 9] ok"), .reply("OK [READ-ONLY] opened")]
    }

    /// With gaps between the numbers, one answer for the whole folder would be longer than what is read.
    @Test func aLargeFolderIsSearchedInParts() async throws {
        let all = (1...10_000).map { String(4_000_000_000 + $0 * 2) }.joined(separator: ",")
        let script = Self.openLarge(50_000) + [
            .expectTagged("UID SEARCH RETURN (COUNT ALL) 40001:* UNSEEN"), .send(#"* ESEARCH (TAG "A3") UID COUNT 10000 ALL "# + all), .reply("OK"),
        ]
        let (page, _) = try await Self.run(script, opened: false) { try await $0.search([.unseen], in: Self.work, limit: 2) }
        #expect(page.uids == [4_000_020_000, 4_000_019_998] && page.hasMore)
    }

    /// It goes on until it has enough, and a message that is found twice counts once.
    @Test func searchingInPartsGoesOnToTheFirstMessage() async throws {
        let script = Self.openLarge(20_001) + [
            .expectTagged("UID SEARCH RETURN (COUNT ALL) 10002:* UNSEEN UID 1:99"), .send(#"* ESEARCH (TAG "A3") UID COUNT 1 ALL 90"#), .reply("OK"),
            .expectTagged("UID SEARCH RETURN (COUNT ALL) 2:10001 UNSEEN UID 1:99"), .send(#"* ESEARCH (TAG "A4") UID COUNT 2 ALL 80,90"#), .reply("OK"),
            .expectTagged("UID SEARCH RETURN (COUNT ALL) 1:1 UNSEEN UID 1:99"), .send(#"* ESEARCH (TAG "A5") UID COUNT 0"#), .reply("OK"),
        ]
        let (page, _) = try await Self.run(script, opened: false) { try await $0.search([.unseen], in: Self.work, limit: 2, before: 100) }
        #expect(page.uids == [90, 80] && !page.hasMore)
    }

    /// What the server answers for a folder that isn't searched in parts always fits.
    @Test func theLongestAnswerOfOnePartIsRead() async throws {
        let all = (1...10_000).map { String(UInt32.max - UInt32($0) * 2) }.joined(separator: ",")
        for answer in [#"* ESEARCH (TAG "A3") UID COUNT 10000 ALL "# + all, "* SEARCH " + all.replacing(",", with: " ")] {
            let script = Self.openLarge(10_000) + [.expectTagged("UID SEARCH RETURN (COUNT ALL) UNSEEN"), .send(answer), .reply("OK")]
            let (page, _) = try await Self.run(script, opened: false) { try await $0.search([.unseen], in: Self.work, limit: 1) }
            #expect(page.uids == [.max - 2])
        }
    }

    @Test func aMissingFolderIsNotFound() async throws {
        _ = try await Self.run([.expectTagged("EXAMINE \"Work\""), .reply("NO [NONEXISTENT] no")], opened: false) { client in
            await #expect(throws: ReadingError.notFound) { _ = try await client.search([], in: Self.work, limit: 3) }
        }
    }

    // MARK: Overviews

    @Test func overviews() async throws {
        let script: [Step] = [.expectTagged("UID FETCH 4:6,8 (UID FLAGS INTERNALDATE RFC822.SIZE BODY.PEEK[HEADER.FIELDS (\(Self.fields))])")]
            + Self.literal("* 1 FETCH (UID 4 BODY[HEADER.FIELDS (From)]", "From: Ann <ann@example.com>\nSubject: =?utf-8?q?H=C3=A9?=\n\n",
                           #" FLAGS (\Seen) INTERNALDATE " 1-Mar-2024 00:00:00 +0100" RFC822.SIZE 99)"#)
            + Self.literal("* 2 FETCH (UID 5 BODY[HEADER.FIELDS (From)]", "From: bob@example.com\n\n", ")")
            // Not asked for.
            + [.send("* 3 FETCH (UID 7 FLAGS ())"), .send("* 4 FETCH (UID 6 BODY[HEADER.FIELDS (From)] NIL)"), .reply("OK")]
        let connection = TestConnection()
        let (overviews, commands) = try await Self.run(script, connection: connection) { client in
            try await client.overviews(of: [5, 8, 6, 4], in: Self.work, uidValidity: 9)
        }
        #expect(overviews.map(\.reference.uid) == [5, 4])
        #expect(overviews[1].flags == [#"\Seen"#])
        #expect(overviews[1].received == 1709247600)
        #expect(overviews[1].size == 99)
        let subject = overviews[1].header.first(named: "Subject")
        #expect(subject.map(overviews[1].header.decodedText) == "Hé")
        #expect(commands.count == 3)
    }

    static let dates: [(String, Int64?)] = [
        ("17-Jul-1996 02:44:25 -0700", 837596665), ("01-Jan-1970 00:00:00 +0000", 0), (" 9-Feb-2000 23:59:60 +0530", 950121000),
        ("31-Dec-1969 23:59:59 +0000", -1), ("17-Foo-1996 02:44:25 -0700", nil), ("17-Jul-1996 02:44 -0700", nil), ("", nil),
        ("17-Jul-1996 24:44:25 -0700", nil), ("-1-Jul-1996 02:44:25 -0700", nil),
    ]

    @Test(arguments: dates) func internalDates(_ text: String, _ seconds: Int64?) { #expect(InternalDate.seconds(text) == seconds) }

    // MARK: Text

    static let mixed = """
        From: ann@example.com
        Subject: Plan
        Content-Type: multipart/mixed; boundary=b

        --b
        Content-Type: text/plain; charset=iso-8859-1
        Content-Transfer-Encoding: quoted-printable

        Gr=FC=DFe
        --b
        Content-Type: application/pdf; name=a.pdf
        Content-Transfer-Encoding: base64

        aGVsbG8=
        --b--

        """
    static let structure = """
        BODYSTRUCTURE (("TEXT" "PLAIN" ("CHARSET" "iso-8859-1") NIL NIL "QUOTED-PRINTABLE" 9 1)("APPLICATION" "PDF" \
        ("NAME" "../a.pdf") NIL NIL "BASE64" 8 NIL ("ATTACHMENT" ("FILENAME*" "utf-8''pl%C3%A4n.pdf")))\
        ("MESSAGE" "RFC822" NIL NIL NIL "7BIT" 40 (NIL "Hi" NIL NIL NIL NIL NIL NIL NIL NIL) ("IMAGE" "PNG" NIL NIL NIL "BASE64" 9) 3) "MIXED")
        """
    static let textCommand = "UID FETCH 5 (UID FLAGS INTERNALDATE RFC822.SIZE BODYSTRUCTURE BODY.PEEK[]<0.524288>)"

    @Test func textAndAttachments() async throws {
        let script = [.expectTagged(Self.textCommand)] + Self.literal("* 1 FETCH (UID 5 BODY[]<0>", Self.mixed, " \(Self.structure))") + [.reply("OK")]
        let (message, commands) = try await Self.run(script) { try await $0.text(of: Self.reference, limit: 1000) }
        #expect(message.pieces.map(\.text) == ["Grüße"])
        #expect(message.pieces.allSatisfy { !$0.isHTML && !$0.isTruncated && !$0.isGuessed })
        #expect(message.attachments.map(\.number) == [[2], [3]])
        #expect(message.attachments[0].name == "plän.pdf")
        #expect(message.attachments[0].type.lowercased() == "application/pdf")
        #expect(message.attachments[1].type.lowercased() == "message/rfc822")
        #expect(message.isComplete)
        #expect(message.overview.header.first(named: "Subject") != nil)
        #expect(commands.count == 3)
    }

    /// Only the start of a large message is fetched, through a buffer of fixed size.
    @Test func aLargeMessageIsNotFetchedWhole() async throws {
        let start = "From: ann@example.com\r\n\r\n"
        let bytes = Array(start.utf8) + [UInt8](repeating: 0x61, count: 524_288 - start.utf8.count)
        let connection = TestConnection()
        let (message, _) = try await Self.run([
            .expectTagged(Self.textCommand), .send("* 1 FETCH (UID 5 RFC822.SIZE 90000000 BODY[]<0> {\(bytes.count)}"), .sendBytes(bytes),
            .send(")"), .reply("OK"),
        ], connection: connection) { try await $0.text(of: Self.reference, limit: 1000) }
        #expect(!message.isComplete)
        #expect(message.pieces.map(\.text.count) == [1000])
        #expect(message.pieces.map(\.isTruncated) == [true])
        #expect(connection.counts.largestReceiveBuffer <= 2 * (128 * 1024 + 2))
    }

    @Test func aMissingMessageIsNotFound() async throws {
        let (_, commands) = try await Self.run([.expectTagged(Self.textCommand), .reply("OK")]) { client in
            await #expect(throws: ReadingError.notFound) { _ = try await client.text(of: Self.reference, limit: 1000) }
            let old = MessageReference(folder: Self.work, uidValidity: 8, uid: 5)
            await #expect(throws: ReadingError.folderRebuilt) { _ = try await client.text(of: old, limit: 1000) }
        }
        #expect(commands.count == 3)
    }

    // MARK: Attachments

    static let describeCommand = "UID FETCH 5 (UID FLAGS INTERNALDATE RFC822.SIZE BODYSTRUCTURE BODY.PEEK[HEADER.FIELDS (\(fields) "
        + "Content-Type Content-Disposition Content-Transfer-Encoding)] BODY.PEEK[2.MIME])"
    static let description: [Step] = [.expectTagged(describeCommand)]
        + literal("* 1 FETCH (UID 5 BODY[HEADER.FIELDS (From)]", "From: ann@example.com\n\n", " \(structure)").dropLast()
        + [.sendBytes(Array(" \(structure) BODY[2.MIME] {37}\r\n".utf8)), .sendBytes(Array("Content-Transfer-Encoding: base64\r\n\r\n".utf8)), .send(")"), .reply("OK")]

    @Test func attachmentsAreDecoded() async throws {
        let (result, commands) = try await Self.run(Self.description + [
            .expectTagged("UID FETCH 5 (UID BODY.PEEK[2])"), .send("* 1 FETCH (UID 5 BODY[2] {8}"), .sendBytes(Array("aGVsbG8=".utf8)),
            .send(")"), .reply("OK"),
        ]) { client in
            var text = ""
            var names: [String?] = []
            let isDamaged = try await client.attachment([2], in: Self.reference, limit: 100) { overview, info in
                #expect(overview.header.first(named: "From") != nil)
                names.append(info.name)
            } receive: { text += $0.readableView.string(in: $0) }
            return (text, names, isDamaged)
        }
        #expect(result.0 == "hello")
        #expect(result.1 == ["plän.pdf"])
        #expect(!result.2)
        #expect(commands.count == 4)
    }

    /// When the check refuses, the content isn't even fetched.
    @Test func aRefusedAttachmentIsNotFetched() async throws {
        struct Refused: Error {}
        let (_, commands) = try await Self.run(Self.description) { client in
            await #expect(throws: Refused.self) {
                _ = try await client.attachment([2], in: Self.reference, limit: 100) { _, _ in throw Refused() } receive: { _ in
                    Issue.record("content was handed on")
                }
            }
        }
        #expect(commands.count == 3)
    }

    @Test func largeOrUnknownAttachmentsAreRefused() async throws {
        _ = try await Self.run(Self.description) { client in
            await #expect(throws: ReadingError.tooLarge(limit: 7)) {
                _ = try await client.attachment([2], in: Self.reference, limit: 7) { _, _ in } receive: { _ in }
            }
        }
    }
}
