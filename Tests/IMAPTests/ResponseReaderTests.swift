import HTTPCore
import IMAP
import MailCore
import MailTestSupport
import Testing

@Suite(.timeLimit(.minutes(1))) struct ResponseReaderTests {
    /// What came out: responses, and the bytes of each body section.
    enum Event: Equatable, Sendable {
        case section(number: UInt32, size: Int, text: String)
        case response(Response)
    }

    static func append(_ bytes: ArraySlice<UInt8>, to reader: inout ResponseReader) -> Int {
        ByteBuffer(bytes: bytes).withReadableSpan { reader.append($0) }
    }

    static func read(_ pieces: [ArraySlice<UInt8>], limits: ResponseLimits = ResponseLimits()) throws(ResponseError) -> [Event] {
        var reader = ResponseReader(limits: limits)
        var events: [Event] = []
        for piece in pieces {
            var rest = piece
            repeat {
                rest = rest.dropFirst(append(rest, to: &reader))
                while let output = try reader.next() {
                    switch output {
                    case .sectionStart(let number, let size): events.append(.section(number: number, size: size, text: ""))
                    case .sectionPiece(let view):
                        guard case .section(let number, let size, let text)? = events.popLast() else { throw .malformed }
                        events.append(.section(number: number, size: size, text: text + view.string(in: reader.buffer)))
                    case .response(let response): events.append(.response(response))
                    }
                }
            } while !rest.isEmpty
        }
        return events
    }

    /// Reads `text`, whose lines end in LF here, whole and cut at every byte.
    static func events(_ text: String, limits: ResponseLimits = ResponseLimits()) throws -> [Event] {
        let input = Array(text.replacing("\n", with: "\r\n").utf8)
        let mismatch = SplitCheck.mismatch(in: input) { pieces throws(ResponseError) in try read(pieces, limits: limits) }
        #expect(mismatch == nil)
        return try read([input[...]], limits: limits)
    }

    static func response(_ text: String) throws -> Response {
        let events = try events(text + "\n")
        guard events.count == 1, case .response(let response) = events[0] else { throw ResponseError.malformed }
        return response
    }

    static func message(_ text: String) throws -> (Response, FetchedMessage) {
        let response = try response(text)
        guard case .fetch(let message) = response.content else { throw ResponseError.malformed }
        return (response, message)
    }

    // MARK: Status

    @Test func taggedReplies() throws {
        let response = try Self.response("a1 OK [READ-ONLY] EXAMINE completed")
        guard case .tagged(let tag, let status) = response.content else { Issue.record("not tagged"); return }
        #expect(response.text(tag) == "a1")
        #expect(status.condition == .ok)
        #expect(status.code == .readOnly)
        #expect(response.text(status.text) == "EXAMINE completed")
    }

    static let codes: [(String, Status.Code?)] = [
        ("* OK ready", nil), ("* NO [AUTHENTICATIONFAILED] no", .authenticationFailed), ("* OK [UIDVALIDITY 3857529045] ok", .uidValidity(3_857_529_045)),
        ("* OK [uidnext 4392] ok", .uidNext(4392)), ("* OK [UNSEEN 12] ok", .unseen(12)), ("* BYE [UNAVAILABLE]", .unavailable),
        ("* OK [X-NEW \"a\" (b)] ok", .other), ("* OK [UIDNEXT x] ok", .other),
        ("* NO [TOOBIG] no", .tooBig), ("* OK [APPENDUID 38505 3955] ok", .appendUID(uidValidity: 38505, uid: 3955)),
        ("* OK [COPYUID 7 304,319:320 3958:3956] ok", .copyUID(uidValidity: 7, from: [304...304, 319...320], to: [3956...3958])),
        ("* OK [COPYUID 7 5] ok", .other), ("* OK [COPYUID 7 0 1] ok", .other), ("* OK [COPYUID] ok", .other), ("* OK [APPENDUID 7 *] ok", .other),
        ("* OK [no end", nil), ("* OK", nil), ("* BAD ", nil),
    ]

    @Test(arguments: codes) func responseCodes(_ line: String, _ code: Status.Code?) throws {
        guard case .status(let status) = try Self.response(line).content else { Issue.record("not a status"); return }
        #expect(status.code == code)
    }

    @Test func codesWithLists() throws {
        let response = try Self.response(#"* OK [PERMANENTFLAGS (\Seen $Junk \*)] Limited"#)
        guard case .status(let status) = response.content, case .permanentFlags(let flags)? = status.code else {
            Issue.record("no flags"); return
        }
        #expect(flags.map(response.text) == [#"\Seen"#, "$Junk", #"\*"#])
        let greeting = try Self.response("* OK [CAPABILITY IMAP4rev1 AUTH=PLAIN] hello")
        guard case .status(let ready) = greeting.content, case .capabilities(let names)? = ready.code else {
            Issue.record("no capabilities"); return
        }
        #expect(names.map(greeting.text) == ["IMAP4rev1", "AUTH=PLAIN"])
    }

    /// Text for people may end like a literal. Waiting for one would swallow the next response.
    @Test func textThatLooksLikeALiteral() throws {
        for line in ["* OK see {5}", "a1 NO see {5}", "+ see {5}", "* BYE {3}"] {
            #expect(try Self.events(line + "\n* 5 EXISTS\n").count == 2)
        }
    }

    @Test func continuation() throws {
        let response = try Self.response("+ go ahead")
        guard case .continuation(let text) = response.content else { Issue.record("not a continuation"); return }
        #expect(response.text(text) == "go ahead")
        #expect(try Self.response("+").content == .continuation(text: ByteView(offset: 1, length: 0)))
    }

    // MARK: Folders

    @Test func folders() throws {
        let response = try Self.response(#"* LIST (\HasNoChildren \Sent) "/" "Sent \"old\" mail""#)
        guard case .list(let folder) = response.content else { Issue.record("not a folder"); return }
        #expect(folder.attributes.map(response.text) == [#"\HasNoChildren"#, #"\Sent"#])
        #expect(folder.delimiter == UInt8(ascii: "/"))
        #expect(response.text(folder.name) == #"Sent "old" mail"#)

        for line in ["* LIST () NIL INBOX", "* LIST () NIL {5}\nINBOX", #"* LIST () NIL INBOX ("CHILDINFO" ("SUBSCRIBED"))"#] {
            let response = try Self.response(line)
            guard case .list(let folder) = response.content else { Issue.record("not a folder"); return }
            #expect(folder.delimiter == nil)
            #expect(response.text(folder.name) == "INBOX")
        }
    }

    @Test func folderStatus() throws {
        guard case .folderStatus(let status) = try Self.response(
            "* STATUS blurdybloop (MESSAGES 231 UIDNEXT 44292 HIGHESTMODSEQ 7011231777 UNSEEN 3) ").content else {
            Issue.record("not a status"); return
        }
        #expect(status.messages == 231)
        #expect(status.uidNext == 44292)
        #expect(status.unseen == 3)
        #expect(status.uidValidity == nil)
    }

    @Test func changesInTheOpenFolder() throws {
        #expect(try Self.response("* 23 EXISTS").content == .exists(23))
        #expect(try Self.response("* 0 exists").content == .exists(0))
        #expect(try Self.response("* 44 EXPUNGE").content == .expunge(44))
        #expect(try Self.response("* 5 RECENT").content == .other)
        #expect(try Self.response("* XNEW (a {3}\nabc \"b\") c").content == .other)
        let response = try Self.response(#"* FLAGS (\Answered \Seen)"#)
        guard case .flags(let flags) = response.content else { Issue.record("no flags"); return }
        #expect(flags.map(response.text) == [#"\Answered"#, #"\Seen"#])
    }

    // MARK: Search

    @Test func searchResults() throws {
        #expect(try Self.response("* SEARCH 2 84 882").content == .search([2, 84, 882]))
        #expect(try Self.response("* SEARCH").content == .search([]))
        #expect(try Self.response("* SEARCH ").content == .search([]))
        #expect(try Self.response("* SEARCH 2 5 (MODSEQ 917162500)").content == .search([2, 5]))
    }

    @Test func extendedSearchResults() throws {
        let response = try Self.response(#"* ESEARCH (TAG "a5") UID COUNT 17 ALL 4:18,30,21:20"#)
        guard case .extendedSearch(let result) = response.content else { Issue.record("no result"); return }
        #expect(result.tag.map(response.text) == "a5")
        #expect(result.isUID)
        #expect(result.count == 17)
        #expect(result.all == [4...18, 30...30, 20...21])
        // Huge, but it takes no space.
        guard case .extendedSearch(let everything) = try Self.response("* ESEARCH ALL 1:4294967295").content else {
            Issue.record("no result"); return
        }
        #expect(everything.all == [1...UInt32.max])
        guard case .extendedSearch(let nothing) = try Self.response(#"* ESEARCH (TAG "a5")"#).content else { Issue.record("no result"); return }
        #expect(nothing.all.isEmpty)
    }

    // MARK: Messages

    /// The example in RFC 9051 section 7.5.2, on one line.
    @Test func envelope() throws {
        let (response, message) = try Self.message("""
            * 12 FETCH (FLAGS (\\Seen) INTERNALDATE "17-Jul-1996 02:44:25 -0700" RFC822.SIZE 4286 UID 77 ENVELOPE \
            ("Wed, 17 Jul 1996 02:23:25 -0700" {7}\nMinutes (("Ann \\"A\\" Lee" NIL "ann" "example.com")) NIL NIL \
            ((NIL NIL "imap" "example.org")("Bob" NIL "bob" "example.net")) ((NIL NIL "team" NIL)(NIL NIL NIL NIL)) NIL NIL "<B27397@example.com>"))
            """)
        #expect(message.number == 12)
        #expect(message.uid == 77)
        #expect(message.size == 4286)
        #expect(message.flags?.map(response.text) == [#"\Seen"#])
        #expect(message.internalDate.map(response.text) == "17-Jul-1996 02:44:25 -0700")
        guard case .value(let envelope) = message.envelope else { Issue.record("no envelope"); return }
        #expect(envelope.subject.map(response.text) == "Minutes")
        #expect(envelope.from.first?.name.map(response.text) == #"Ann "A" Lee"#)
        #expect(envelope.to.map { $0.mailbox.map(response.text) } == ["imap", "bob"])
        #expect(envelope.cc.map { $0.host == nil } == [true, true])
        #expect(envelope.bcc.isEmpty)
        #expect(envelope.messageID.map(response.text) == "<B27397@example.com>")
    }

    @Test func structure() throws {
        let (response, message) = try Self.message("""
            * 1 FETCH (BODYSTRUCTURE ((("TEXT" "PLAIN" ("CHARSET" "utf-8") NIL NIL "7BIT" 1152 23)("TEXT" "HTML" NIL NIL NIL "BASE64" 4554 73 \
            NIL ("INLINE" NIL) NIL) "ALTERNATIVE" ("BOUNDARY" "x"))("APPLICATION" "PDF" ("NAME" "a.pdf") NIL "The plan" "BASE64" 9000 NIL \
            ("ATTACHMENT" ("FILENAME" "a.pdf" "SIZE" "7000")) NIL)("MESSAGE" "RFC822" NIL NIL NIL "7BIT" 342 (NIL "Hi" NIL NIL NIL NIL NIL NIL NIL NIL) \
            ("TEXT" "PLAIN" NIL NIL NIL "7BIT" 11 1) 9 NIL ("ATTACHMENT" NIL))("MESSAGE" "RFC822" NIL NIL NIL "7BIT" 500 \
            (NIL "Two" NIL NIL NIL NIL NIL NIL NIL NIL) (("TEXT" "PLAIN" NIL NIL NIL "7BIT" 5 1)("IMAGE" "PNG" NIL NIL NIL "BASE64" 50) "MIXED") 20) "MIXED"))
            """)
        guard case .value(let structure) = message.structure else { Issue.record("no structure"); return }
        let parts = structure.parts
        #expect(parts.map(\.number) == [[], [1], [1, 1], [1, 2], [2], [3], [3, 1], [4], [4], [4, 1], [4, 2]])
        #expect(parts.map(\.parent) == [nil, 0, 1, 1, 0, 0, 5, 0, 7, 8, 8])
        #expect(parts.map(\.isMultipart) == [true, true, false, false, false, false, false, false, true, false, false])
        #expect(parts[2].parameters.map { response.text($0.value) } == ["utf-8"])
        #expect(parts[3].disposition.map(response.text) == "INLINE")
        #expect(parts[4].dispositionParameters.map { response.text($0.name) } == ["FILENAME", "SIZE"])
        #expect(parts[4].size == 9000)
        #expect(parts[5].envelope?.subject.map(response.text) == "Hi")
        #expect(parts[5].disposition.map(response.text) == "ATTACHMENT")
    }

    /// A message that isn't multipart is part 1.
    @Test func structureOfAPlainMessage() throws {
        let (_, message) = try Self.message(#"* 1 FETCH (BODY ("TEXT" "PLAIN" NIL NIL NIL "7BIT" 11 1))"#)
        guard case .value(let structure) = message.structure else { Issue.record("no structure"); return }
        #expect(structure.parts.map(\.number) == [[1]])
    }

    /// One odd message doesn't spoil the list it is in.
    @Test func unreadableItemsAreSkipped() throws {
        let (_, message) = try Self.message(#"* 1 FETCH (ENVELOPE ("only" {3}\#nabc) BODYSTRUCTURE (1 2 ("x")) X-NEW (a (b) "c)") UID 9)"#)
        #expect(message.envelope == .unreadable)
        #expect(message.structure == .unreadable)
        #expect(message.uid == 9)
    }

    // MARK: Body sections

    @Test func sectionsAreHandedOn() throws {
        let body = "a1 OK fake\n* 1 EXPUNGE\n"
        let events = try Self.events("* 7 FETCH (BODY[1.MIME] {25}\n\(body) UID 70 BODY[2]<100> {2}\n)  BODY[HEADER.FIELDS (To)] \"x\" BODY[9] NIL)\n* 8 EXISTS\n")
        #expect(events.count == 4)
        #expect(events[0] == .section(number: 7, size: 25, text: "a1 OK fake\r\n* 1 EXPUNGE\r\n".prefixText(25)))
        #expect(events[1] == .section(number: 7, size: 2, text: ") "))
        guard case .response(let response) = events[2], case .fetch(let message) = response.content else { Issue.record("no message"); return }
        #expect(message.uid == 70)
        #expect(message.sections.map { response.text($0.name) } == ["1.MIME", "2", "HEADER.FIELDS (To)", "9"])
        #expect(message.sections.map(\.origin) == [nil, 100, nil, nil])
        #expect(message.sections[0].content == .handedOn(size: 25))
        #expect(message.sections[3].content == .missing)
    }

    /// A body section can be far larger than what the reader keeps.
    @Test func aLargeSectionIsNotKept() throws {
        var limits = ResponseLimits()
        (limits.lineLength, limits.responseSize) = (1000, 1000)
        let body = [UInt8](repeating: 0x78, count: 1 << 20)
        let input = Array("* 1 FETCH (BODY[] {\(body.count)}\r\n".utf8) + body + Array(")\r\n".utf8)
        var reader = ResponseReader(limits: limits)
        var received = 0
        var isDone = false
        var rest = input[...]
        while !rest.isEmpty {
            rest = rest.dropFirst(Self.append(rest.prefix(4096), to: &reader))
            while let output = try reader.next() {
                if case .sectionPiece(let piece) = output { received += piece.length }
                if case .response = output { isDone = true }
            }
        }
        #expect(received == body.count)
        #expect(isDone)
        #expect(reader.buffer.capacity == 2004)
    }

    // MARK: Refused

    static let malformed: [String] = [
        "", "*", "* ", "a1", "a1 MAYBE x", "a1 BYE x", "a1  OK", "* 0 FETCH (UID 1)", "* 1 FETCH", "* 1 FETCH (UID 1", "* 1 FETCH (UID 1))",
        "* 1 FETCH (UID 4294967296)", "* 1 FETCH (UID)", "* SEARCH 1 x", "* SEARCH 99999999999999999999999", "* LIST () \"//\" a", "* LIST () NIL",
        "* 1 FETCH (FLAGS (a) (b)", "* ESEARCH ALL 0", "* 1 FETCH (ENVELOPE (NIL)", "* 1 FETCH (BODY[1 NIL)", "* STATUS a (MESSAGES)",
        "* 1 FETCH (X \"open)", "* 1 FETCH (X \"in {3}\nabc\")", "* 1 FETCH (UID 1 BODY[] ~x)",
    ]

    @Test(arguments: malformed) func malformedResponsesAreRefused(_ line: String) {
        #expect(throws: ResponseError.malformed) { try Self.events(line + "\n") }
    }

    @Test func strayLineEndsAreRefused() {
        for line in ["* OK a\rb\r\n", "* OK a\nb\r\n", "* OK a\0b\r\n"] {
            #expect(throws: ResponseError.malformed) { try Self.read([Array(line.utf8)[...]]) }
        }
    }

    static let small: ResponseLimits = {
        var limits = ResponseLimits()
        (limits.responseSize, limits.literalSize, limits.literals, limits.sectionSize, limits.items, limits.nesting) = (200, 10, 3, 20, 5, 4)
        return limits
    }()

    static let tooMuch: [(String, ResponseError.Limit)] = [
        ("* SEARCH 1 2 3 4 5 6", .items), ("* CAPABILITY a b c d e f", .items), ("* 1 FETCH (X ((((a)))))", .nesting),
        ("* 1 FETCH (ENVELOPE (NIL NIL (((((NIL", .nesting), ("* 1 FETCH (X {11}", .literalSize), ("* 1 FETCH (BODY[] {21}", .sectionSize),
        ("* 1 FETCH (X {99999999999999999999999}", .literalSize), ("* LIST () NIL {1}\na{1}\na{1}\na{1}", .literals),
        ("* OK " + String(repeating: "x", count: 200), .responseSize), ("* ESEARCH ALL 1,2,3,4,5,6", .items),
    ]

    @Test(arguments: tooMuch) func limitsHold(_ text: String, _ limit: ResponseError.Limit) {
        #expect(throws: ResponseError.overLimit(limit)) { try Self.events(text + "\n", limits: Self.small) }
    }

    /// Very deep nesting ends at the limit, not at the end of the stack.
    @Test func deepNestingIsRefused() {
        let input = Array(("* 1 FETCH (BODYSTRUCTURE " + String(repeating: "(", count: 100_000) + "\r\n").utf8)
        #expect(throws: ResponseError.overLimit(.nesting)) { try Self.read([input[...]]) }
    }

    @Test func anErrorIsFinal() {
        var reader = ResponseReader()
        _ = Self.append(Array("bad\r\n* 1 EXISTS\r\n".utf8)[...], to: &reader)
        for _ in 0..<2 { #expect(throws: ResponseError.malformed) { try reader.next() } }
    }
}

extension String {
    /// The first `count` bytes.
    fileprivate func prefixText(_ count: Int) -> String { String(decoding: utf8.prefix(count), as: UTF8.self) }
}
