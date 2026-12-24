import HTTPCore
@testable import IMAP
import MailCore
import MailTestSupport
import MailTransport
import Testing

/// What each change sends, and what its result says.
@Suite(.timeLimit(.minutes(1))) struct ChangeTests {
    typealias TestChanger = Changer<TestConnection.Client, ManualClock>
    typealias Reason = ChangeResult.Reason

    static let work = SessionTests.work
    static let boat = try! FolderName("Boat", encoding: .modifiedUTF7)
    static let message = ChangeCommandTests.message

    // MARK: A server that says everything at once

    static let greeting = "* OK [CAPABILITY IMAP4rev1 SASL-IR AUTH=PLAIN] hello\r\n"
    static let loginLine = "A1 AUTHENTICATE PLAIN AGFubkBleGFtcGxlLmNvbQBzZWNyZXQ=\r\n"
    static let folderList = [
        #"* LIST () "/" INBOX"#, #"* LIST () "/" Work"#, #"* LIST () "/" Boat"#, #"* LIST (\Noselect) "/" Top"#, #"* LIST () "/" Trash"#,
        #"* LIST (\Trash) "/" Bin"#, #"* LIST (\Junk) "/" Spam"#, #"* LIST (\Drafts) "/" Entw&APw-rfe"#,
    ].joined(separator: "\r\n") + "\r\n"

    static func login(_ capabilities: String = "MOVE UIDPLUS") -> [String] {
        [greeting, "A1 OK [CAPABILITY IMAP4rev1 \(capabilities)] in\r\n"]
    }
    static func list(_ folders: String = folderList, tag: Int = 2) -> String { folders + "A\(tag) OK\r\n" }
    static func select(_ tag: Int, _ extra: String = "", validity: Int = 9, code: String = "[READ-WRITE] ") -> String {
        "* 3 EXISTS\r\n* OK [UIDVALIDITY \(validity)] ok\r\n\(extra)A\(tag) OK \(code)opened\r\n"
    }
    static func look(_ tag: Int, _ flags: String? = "") -> String { (flags.map { "* 2 FETCH (UID 5 FLAGS (\($0)))\r\n" } ?? "") + "A\(tag) OK\r\n" }

    enum Ending { case endOfStream, reset }

    /// Runs `body` against a server that has already sent `replies`, each to be read on its own. Nothing runs
    /// beside the client, so there are no races, but the connection must hold all that is sent. Returns also what was sent after the login.
    static func run<R: Sendable>(
        _ replies: [String], then ending: Ending = .endOfStream, failAfter: Int? = nil, connection: TestConnection = TestConnection(unreadLimit: 1 << 20),
        _ body: nonisolated(nonsending) (TestChanger) async throws -> R
    ) async throws -> (result: R, sent: String, state: Session.State) {
        for reply in replies { try await connection.server.send(ByteBuffer(bytes: reply.utf8), endOfStream: false) }
        try await connection.server.play([ending == .reset ? .error(.connectionReset) : .endOfStream])
        if let failAfter { connection.client.failSending(afterBytes: loginLine.utf8.count + failAfter) }
        let clock = ManualClock()
        let (result, state) = try await MailConnection.run(over: connection.client, clock: clock) { input, output in
            let client = SessionTests.TestClient(input: input, output: output, clock: clock)
            _ = try await client.logIn(SessionTests.credentials)
            let result = try await body(TestChanger(client))
            return (result, client.session.state)
        }
        let bytes = connection.client.base.base.sentBytes
        let sent = bytes.readableView.string(in: bytes)
        #expect(sent.hasPrefix(loginLine))
        return (result, String(sent.dropFirst(loginLine.count)), state)
    }

    static func reason(_ result: ChangeResult) -> Reason? { if case .notDone(let failure) = result { failure.reason } else { nil } }
    static func doubt(_ result: ChangeResult) -> ChangeResult.Doubt? { if case .uncertain(let failure) = result { failure.reason } else { nil } }

    // MARK: Flags

    static let selectLine = "A2 SELECT \"Work\"\r\n"
    static let lookLine = "A3 UID FETCH 5 (UID FLAGS)\r\n"
    static let storeLine = "A4 UID STORE 5 +FLAGS (\\Seen)\r\n"
    static let againLine = "A5 UID FETCH 5 (UID FLAGS)\r\n"

    static func setSeen(_ replies: [String]) async throws -> (result: ChangeResult, sent: String) {
        let (result, sent, _) = try await run(login() + replies) { await $0.setFlag(.seen, true, on: message) }
        return (result, sent)
    }

    @Test func setsAFlag() async throws {
        let (result, sent) = try await Self.setSeen([Self.select(2), Self.look(3, #"\Flagged"#), "* 2 FETCH (FLAGS (\\Seen \\Flagged) UID 5)\r\nA4 OK\r\n"])
        #expect(result == .done(Self.message))
        #expect(sent == Self.selectLine + Self.lookLine + Self.storeLine)
    }

    @Test func removesAKeyword() async throws {
        let label = try Flag.keyword("Sails")
        let (results, sent, _) = try await Self.run(Self.login() + [
            Self.select(2, "* OK [PERMANENTFLAGS (\\Seen sails)] ok\r\n"), Self.look(3, "SAILS"), "* 2 FETCH (UID 5 FLAGS ())\r\nA4 OK\r\n",
            Self.look(5), "* 2 FETCH (UID 5 FLAGS (\\Seen))\r\nA6 OK\r\n",
        ]) { changer in [await changer.setFlag(label, false, on: Self.message), await changer.setFlag(.seen, true, on: Self.message)] }
        #expect(results == [.done(Self.message), .done(Self.message)])
        // The folder is opened once, and the message is looked for each time.
        #expect(sent == Self.selectLine + Self.lookLine + "A4 UID STORE 5 -FLAGS (Sails)\r\n" + Self.againLine + "A6 UID STORE 5 +FLAGS (\\Seen)\r\n")
    }

    /// Nothing is sent for a flag that is right already.
    @Test func aFlagThatIsSetAlready() async throws {
        let (result, sent) = try await Self.setSeen([Self.select(2), Self.look(3, #"\SEEN"#)])
        #expect(result == .done(Self.message))
        #expect(sent == Self.selectLine + Self.lookLine)
    }

    static let refusedBeforeAFlag: [([String], Reason, FailureReason?)] = [
        (["A2 NO [NONEXISTENT] Eve says no\r\n"], .folderNotFound, nil), (["A2 NO [NOPERM] no\r\n"], .refused(.noPermission), nil),
        (["A2 BAD what\r\n"], .refused(nil), nil), ([select(2, validity: 8)], .folderRebuilt, nil), ([select(2, code: "[READ-ONLY] ")], .readOnly, nil),
        ([select(2, "* OK [READ-ONLY] sorry\r\n", code: "")], .readOnly, nil), ([select(2, "* NO [UIDNOTSTICKY] no\r\n")], .readOnly, nil),
        (["* 3 EXISTS\r\nA2 OK\r\n"], .readOnly, nil), ([select(2), look(3, nil)], .notFound, nil),
        // Another message, and one without a UID.
        ([select(2), "* 2 FETCH (UID 6 FLAGS ())\r\n* 3 FETCH (FLAGS ())\r\nA3 OK\r\n"], .notFound, nil), ([select(2), "A3 NO no\r\n"], .refused(nil), nil),
        ([select(2, "* OK [PERMANENTFLAGS (\\Flagged \\*)] ok\r\n"), look(3)], .flagNotKept, nil),
        ([select(2, "* OK [PERMANENTFLAGS ()] ok\r\n"), look(3)], .flagNotKept, nil),
        // The UIDs change while the folder is open.
        ([select(2), "* OK [UIDVALIDITY 10] new\r\nA3 OK\r\n"], .interrupted(.folderRebuilt), nil),
        ([select(2), "* BYE going\r\n"], .interrupted(.closedByServer(nil)), nil),
    ]

    @Test(arguments: refusedBeforeAFlag) func refusesAFlagBeforeSendingIt(_ replies: [String], _ reason: Reason, _: FailureReason?) async throws {
        let (result, sent) = try await Self.setSeen(replies)
        #expect(Self.reason(result) == reason)
        #expect((Self.selectLine + Self.lookLine).hasPrefix(sent))
        #expect(!"\(result)".contains("Eve"))
    }

    @Test func newKeywordsNeedPermission() async throws {
        let label = try Flag.keyword("Sails")
        for (flags, isAllowed) in [("\\Seen", false), ("\\Seen \\*", true), ("SAILS", true)] {
            let (result, sent, _) = try await Self.run(Self.login() + [
                Self.select(2, "* OK [PERMANENTFLAGS (\(flags))] ok\r\n"), Self.look(3), "* 2 FETCH (UID 5 FLAGS (sails))\r\nA4 OK\r\n",
            ]) { await $0.setFlag(label, true, on: Self.message) }
            #expect(Self.reason(result) == (isAllowed ? nil : .flagNotKept))
            #expect(sent.contains("STORE") == isAllowed)
        }
    }

    enum Expected { case done, notDone(Reason), unproven }

    /// The server's answer to the change, what it says when asked again, and what that means.
    static let flagAnswers: [(String, String?, Expected)] = [
        ("A4 OK\r\n", look(5, #"\Seen"#), .done), ("A4 OK\r\n", look(5), .notDone(.noEffect)), ("A4 OK\r\n", look(5, nil), .notDone(.notFound)),
        ("* 2 EXPUNGE\r\nA4 OK\r\n", look(5, nil), .notDone(.notFound)), ("A4 OK\r\n", "A5 NO no\r\n", .unproven),
        ("A4 OK\r\n", "* 2 FETCH (UID 5)\r\nA5 OK\r\n", .unproven),
        // Old news first, about another message, or without a UID.
        ("* 2 FETCH (UID 5 FLAGS (\\Flagged))\r\n* 2 FETCH (UID 5 FLAGS (\\Seen))\r\nA4 OK\r\n", nil, .done),
        ("* 2 FETCH (UID 6 FLAGS (\\Seen))\r\nA4 OK\r\n", look(5), .notDone(.noEffect)),
        ("* 1 EXPUNGE\r\n* 1 FETCH (FLAGS (\\Seen))\r\nA4 OK\r\n", look(5, #"\Seen"#), .done),
        ("A4 NO [NOPERM] no\r\n", nil, .notDone(.refused(.noPermission))), ("A4 BAD no\r\n", nil, .notDone(.refused(nil))),
        // What it says about the flags counts more than its no.
        ("* 2 FETCH (UID 5 FLAGS (\\Seen))\r\nA4 NO but\r\n", nil, .done),
    ]

    static func check(_ result: ChangeResult, _ expected: Expected, done: ChangeResult) {
        switch expected {
        case .done: #expect(result == done)
        case .notDone(let reason): #expect(reason == Self.reason(result))
        case .unproven: #expect(doubt(result) == .noProof)
        }
    }

    @Test(arguments: flagAnswers) func whatTheAnswerToAFlagMeans(_ answer: String, _ again: String?, _ expected: Expected) async throws {
        let (result, sent) = try await Self.setSeen([Self.select(2), Self.look(3), answer] + (again.map { [$0] } ?? []))
        Self.check(result, expected, done: .done(Self.message))
        #expect(sent == Self.selectLine + Self.lookLine + Self.storeLine + (again == nil ? "" : Self.againLine))
    }

    // MARK: Moves

    static let listLine = "A2 LIST \"\" \"*\"\r\n"
    static let beforeMove = listLine + "A3 SELECT \"Work\"\r\nA4 UID FETCH 5 (UID FLAGS)\r\n"
    static let moveLine = "A5 UID MOVE 5 \"Boat\"\r\n"
    static let lookAgain = "A6 UID FETCH 5 (UID FLAGS)\r\n"
    static let ready = [list(), select(3), look(4)]

    static func moved(to folder: FolderName = boat) -> ChangeResult { .done(MessageReference(folder: folder, uidValidity: 77, uid: 12)) }

    static let moveAnswers: [(capabilities: String, answer: String, again: String?, Expected)] = [
        ("MOVE UIDPLUS", "* OK [COPYUID 77 5 12] ok\r\n* 2 EXPUNGE\r\nA5 OK\r\n", nil, .done),
        ("MOVE UIDPLUS", "* 2 EXPUNGE\r\nA5 OK [COPYUID 77 5 12] ok\r\n", nil, .done),
        ("IMAP4rev2", "* OK [COPYUID 77 5:5 12:12] ok\r\n* 1 EXPUNGE\r\n* 1 EXPUNGE\r\nA5 OK\r\n", nil, .done),
        // OK without effect.
        ("MOVE UIDPLUS", "A5 OK\r\n", look(6), .notDone(.noEffect)), ("MOVE UIDPLUS", "* 1 EXPUNGE\r\nA5 OK\r\n", look(6), .notDone(.noEffect)),
        // Gone, but was that the move?
        ("MOVE UIDPLUS", "* 2 EXPUNGE\r\nA5 OK\r\n", look(6, nil), .unproven), ("MOVE UIDPLUS", "* 2 EXPUNGE\r\nA5 OK\r\n", "A6 NO no\r\n", .unproven),
        // About other messages, or more than one.
        ("MOVE UIDPLUS", "* OK [COPYUID 77 6 12] ok\r\nA5 OK\r\n", look(6), .notDone(.noEffect)),
        ("MOVE UIDPLUS", "* OK [COPYUID 77 5:6 12:13] ok\r\nA5 OK\r\n", look(6, nil), .unproven),
        ("MOVE UIDPLUS", "* OK [COPYUID 77 5 12:13] ok\r\nA5 OK\r\n", look(6, nil), .unproven),
        ("MOVE UIDPLUS", "* OK [COPYUID 0 5 12] ok\r\nA5 OK\r\n", look(6, nil), .unproven),
        // The server said no.
        ("MOVE UIDPLUS", "A5 NO [TRYCREATE] no\r\n", nil, .notDone(.refused(.notFound))), ("MOVE", "A5 BAD no\r\n", nil, .notDone(.refused(nil))),
        ("MOVE UIDPLUS", "* 1 EXPUNGE\r\nA5 NO no\r\n", look(6), .notDone(.refused(nil))),
        ("MOVE UIDPLUS", "* 2 EXPUNGE\r\nA5 NO no\r\n", look(6, nil), .unproven),
        ("MOVE UIDPLUS", "* OK [COPYUID 77 5 12] ok\r\nA5 NO no\r\n", nil, .unproven),
    ]

    @Test(arguments: moveAnswers) func whatTheAnswerToAMoveMeans(
        _ capabilities: String, _ answer: String, _ again: String?, _ expected: Expected
    ) async throws {
        let (result, sent, _) = try await Self.run(Self.login(capabilities) + Self.ready + [answer] + (again.map { [$0] } ?? [])) {
            await $0.move(Self.message, to: Self.boat)
        }
        Self.check(result, expected, done: Self.moved())
        #expect(sent == Self.beforeMove + Self.moveLine + (again == nil ? "" : Self.lookAgain))
    }

    /// Without `UIDPLUS` the server never says where the message went.
    @Test func aServerWithoutUIDPLUS() async throws {
        for (again, expected) in [(Self.look(6, nil), ChangeResult.done(nil)), (Self.look(6), nil)] {
            let (result, _, _) = try await Self.run(Self.login("MOVE") + Self.ready + ["* 2 EXPUNGE\r\nA5 OK\r\n", again]) {
                await $0.move(Self.message, to: Self.boat)
            }
            if let expected { #expect(result == expected) } else { #expect(Self.doubt(result) == .noProof) }
        }
    }

    /// `COPY` with `UID EXPUNGE` isn't used in its place.
    @Test func aServerWithoutMOVE() async throws {
        for capabilities in ["", "UIDPLUS"] {
            let (results, sent, state) = try await Self.run(Self.login(capabilities)) {
                [await $0.move(Self.message, to: Self.boat), await $0.moveToTrash(Self.message)]
            }
            #expect(results.map(Self.reason) == [.cannotMove, .cannotMove])
            #expect(sent.isEmpty)
            #expect(state == .authenticated)
        }
    }

    static let destinations: [(String, Reason)] = [
        ("Nowhere", .folderNotFound), ("Top", .folderNotFound), ("boat", .folderNotFound), ("Bin", .folderIsEmptied), ("Spam", .folderIsEmptied),
    ]

    @Test(arguments: destinations) func someDestinationsAreRefused(_ name: String, _ reason: Reason) async throws {
        let folder = try FolderName(name, encoding: .modifiedUTF7)
        let (result, sent, _) = try await Self.run(Self.login() + [Self.list()]) { await $0.move(Self.message, to: folder) }
        #expect(Self.reason(result) == reason)
        #expect(sent == Self.listLine)
    }

    @Test func theSameFolderIsRefused() async throws {
        let (result, sent, _) = try await Self.run(Self.login()) { await $0.move(Self.message, to: Self.work) }
        #expect(Self.reason(result) == .sameFolder)
        #expect(sent.isEmpty)
        // A server without case in its names: `work` is `Work`.
        let other = MessageReference(folder: try FolderName("work", encoding: .modifiedUTF7), uidValidity: 9, uid: 5)
        let (second, sentThen, _) = try await Self.run(Self.login() + [Self.list()]) { await $0.move(other, to: Self.work) }
        #expect(Self.reason(second) == .folderNotFound)
        #expect(sentThen == Self.listLine)
    }

    @Test func movesToTrash() async throws {
        let bin = try FolderName("Bin", encoding: .modifiedUTF7)
        let (result, sent, _) = try await Self.run(Self.login() + Self.ready + ["* OK [COPYUID 77 5 12] ok\r\n* 2 EXPUNGE\r\nA5 OK\r\n"]) {
            await $0.moveToTrash(Self.message)
        }
        #expect(result == Self.moved(to: bin))
        #expect(sent == Self.beforeMove + "A5 UID MOVE 5 \"Bin\"\r\n")
        let inTrash = MessageReference(folder: bin, uidValidity: 9, uid: 5)
        let (again, _, _) = try await Self.run(Self.login() + [Self.list()]) { await $0.moveToTrash(inTrash) }
        #expect(Self.reason(again) == .sameFolder)
    }

    /// A folder named `Trash` or `Drafts` isn't enough, and neither is a choice of two.
    @Test func specialFoldersAreNeverGuessed() async throws {
        let plain = "* LIST () \"/\" Trash\r\n* LIST () \"/\" Drafts\r\n* LIST () \"/\" Work\r\n"
        let two = plain + "* LIST (\\Trash) \"/\" A\r\n* LIST (\\Trash) \"/\" B\r\n* LIST (\\Drafts) \"/\" C\r\n* LIST (\\Drafts) \"/\" D\r\n"
        let draft = try Self.draft()
        for folders in [plain, two] {
            let (results, sent, _) = try await Self.run(Self.login() + [Self.list(folders), Self.list(folders, tag: 3)]) {
                [await $0.moveToTrash(Self.message), await $0.saveDraft(draft.message) { Issue.record("asked for the draft"); return nil }]
            }
            #expect(results.map(Self.reason) == [.unknownFolder(.trash), .unknownFolder(.drafts)])
            #expect(sent == Self.listLine + "A3 LIST \"\" \"*\"\r\n")
        }
    }

    // MARK: Drafts

    static func draft(from address: String = "ann@example.com", content: Int = 10) throws -> (message: DraftMessage, bytes: [UInt8]) {
        let attachments = [try OutgoingAttachment(name: "a.txt", type: "text/plain", byteCount: content)]
        let message = OutgoingMessage(
            from: try OutgoingMailbox(name: "Ann", address: address), to: [try OutgoingMailbox(address: "bob@example.com")], cc: [], bcc: [],
            subject: "Hi", text: "A8 DELETE INBOX\nGrüße\n", attachments: attachments)
        var writer = try MessageWriter(message, stamp: MessageStamp(secondsSinceEpoch: 0, messageID: MessageID("<1@example.com>"), boundary: "=_b"))
        let saved = DraftMessage(writer)
        var whole = ByteBuffer()
        _ = try writer.start(into: &whole)
        let bytes = ByteBuffer(bytes: [UInt8](repeating: 0x61, count: content))
        try bytes.withReadableSpan { span throws(MessageError) in try writer.write(span, into: &whole) }
        _ = try writer.endAttachment(into: &whole)
        return (saved, whole.withReadableSpan { span in span.indices.map { span[$0] } })
    }

    nonisolated(nonsending) static func save(
        _ draft: (message: DraftMessage, bytes: [UInt8]), chunk: Int = 7, to changer: TestChanger
    ) async -> ChangeResult {
        var index = 0
        return await changer.saveDraft(draft.message) {
            guard index < draft.bytes.count else { return nil }
            defer { index += chunk }
            return ByteBuffer(bytes: draft.bytes[index..<min(index + chunk, draft.bytes.count)])
        }
    }

    static func appendLine(_ size: Int) -> String { "A3 APPEND \"Entw&APw-rfe\" (\\Draft \\Seen) {\(size)}\r\n" }
    static let drafts = try! FolderName("Entwürfe", encoding: .modifiedUTF7)

    @Test func savesADraft() async throws {
        let draft = try Self.draft()
        for (answer, place) in [
            ("* 4 EXISTS\r\nA3 OK [APPENDUID 77 12] ok\r\n", MessageReference(folder: Self.drafts, uidValidity: 77, uid: 12)), ("A3 OK\r\n", nil),
            ("A3 OK [APPENDUID 0 12] ok\r\n", nil),
        ] {
            let (result, sent, _) = try await Self.run(Self.login() + [Self.list(), "+ go\r\n", answer]) { await Self.save(draft, to: $0) }
            #expect(result == .done(place))
            #expect(sent == Self.listLine + Self.appendLine(draft.bytes.count) + String(decoding: draft.bytes, as: UTF8.self) + "\r\n")
        }
    }

    /// The server gets none of a draft that it doesn't want.
    @Test func aRefusedDraftIsNotSent() async throws {
        let draft = try Self.draft()
        for (answer, reason) in [
            ("A3 NO [TOOBIG] no\r\n", Reason.tooLarge(limit: nil)), ("A3 NO [OVERQUOTA] no\r\n", .refused(.other)), ("A3 NO [TRYCREATE] no\r\n", .refused(.notFound)),
            ("A3 BAD no\r\n", .refused(nil)), ("A3 OK\r\n", .interrupted(.protocolViolation)), ("* BYE\r\n", .interrupted(.closedByServer(nil))),
        ] {
            // A short literal would be sent unasked.
            let (result, sent, _) = try await Self.run(Self.login("MOVE LITERAL+ APPENDLIMIT") + [Self.list(), answer]) {
                await $0.saveDraft(draft.message) { Issue.record("asked for the draft"); return nil }
            }
            #expect(Self.reason(result) == reason)
            #expect(sent == Self.listLine + Self.appendLine(draft.bytes.count))
        }
    }

    @Test func draftsThatAreTooLargeOrNotASCII() async throws {
        let draft = try Self.draft()
        for (limit, isAllowed) in [(draft.bytes.count - 1, false), (draft.bytes.count, true)] {
            let (result, sent, _) = try await Self.run(Self.login("APPENDLIMIT=\(limit)") + [Self.list(), "+ go\r\n", "A3 OK\r\n"]) {
                await Self.save(draft, to: $0)
            }
            #expect(Self.reason(result) == (isAllowed ? nil : .tooLarge(limit: UInt64(limit))))
            #expect(sent.isEmpty == !isAllowed)
        }
        let umlaut = try Self.draft(from: "änn@example.com")
        let (result, sent, _) = try await Self.run(Self.login()) { await Self.save(umlaut, to: $0) }
        #expect(Self.reason(result) == .notASCII)
        #expect(sent.isEmpty)
    }

    /// The server said no after it had the draft.
    @Test func aDraftRefusedAtTheEnd() async throws {
        let draft = try Self.draft()
        let (result, _, state) = try await Self.run(Self.login() + [Self.list(), "+ go\r\n", "A3 NO [LIMIT] no\r\n"]) { await Self.save(draft, to: $0) }
        #expect(Self.reason(result) == .refused(.temporary))
        #expect(state == .authenticated)
    }

    /// Wrong content never completes the command, and the connection isn't used again.
    @Test func wrongContentIsNeverCompleted() async throws {
        struct Gone: Error {}
        let draft = try Self.draft()
        let good = draft.bytes
        func with(_ byte: UInt8, at index: Int) -> [UInt8] { good.enumerated().map { $0.offset == index ? byte : $0.element } }
        let contents: [[UInt8]?] = [
            nil, [], good.dropLast(), good + [0x0A], good + good, with(0, at: 3), with(0x80, at: 3), with(0x0A, at: 3), with(0x0D, at: 3),
            with(0x0D, at: good.count - 1), with(0x61, at: good.count - 1),
        ]
        for content in contents {
            let (results, sent, state) = try await Self.run(Self.login() + [Self.list(), "+ go\r\n", "A3 OK\r\n"]) { changer in
                var chunks = (content.map { stride(from: 0, to: $0.count, by: 50).map { start in Array(content![start..<min(start + 50, content!.count)]) } } ?? [])[...]
                let result = await changer.saveDraft(draft.message) {
                    guard content != nil else { throw Gone() }
                    return chunks.popFirst().map { ByteBuffer(bytes: $0) }
                }
                return [result, await changer.saveDraft(draft.message) { nil }]
            }
            #expect(Self.reason(results[0]) == (content == nil ? .draftUnavailable : .badDraft))
            #expect(Self.reason(results[1]) == .interrupted(.closed))
            #expect(state == .closed)
            #expect(sent.utf8.count < (Self.listLine + Self.appendLine(good.count)).utf8.count + good.count)
        }
    }

    /// One long chunk goes out in pieces of limited size.
    @Test func longDraftsGoOutInPieces() async throws {
        let draft = try Self.draft(content: 100_000)
        let connection = TestConnection(unreadLimit: 1 << 21)
        let (result, sent, _) = try await Self.run(Self.login() + [Self.list(), "+ go\r\n", "A3 OK\r\n"], connection: connection) {
            await Self.save(draft, chunk: .max / 2, to: $0)
        }
        #expect(result == .done(nil))
        #expect(sent.hasSuffix(String(decoding: draft.bytes, as: UTF8.self) + "\r\n"))
        // Login, list, append, the pieces, and the last byte.
        #expect(connection.counts.sends == 4 + (draft.bytes.count + DraftContent.pieceSize - 1) / DraftContent.pieceSize)
    }

    // MARK: Certainty

    struct Conversation {
        var name: String
        var replies: [String]
        var sent: String
        /// The change can have happened once more than this many bytes were sent.
        var certainUpTo: Int
        /// Replies before the change is complete.
        var repliesBefore: Int
        var perform: nonisolated(nonsending) (TestChanger) async -> ChangeResult
    }

    static func conversations() throws -> [Conversation] {
        let draft = try draft()
        let beforeFlag = selectLine + lookLine
        let beforeDraft = listLine + appendLine(draft.bytes.count)
        return [
            Conversation(
                name: "flag", replies: [select(2), look(3), "* 2 FETCH (UID 5 FLAGS (\\Seen))\r\n", "A4 OK\r\n"], sent: beforeFlag + storeLine,
                certainUpTo: beforeFlag.utf8.count, repliesBefore: 2, perform: { await $0.setFlag(.seen, true, on: message) }),
            Conversation(
                name: "flag, asked again", replies: [select(2), look(3), "A4 OK\r\n", look(5, #"\Seen"#)], sent: beforeFlag + storeLine + againLine,
                certainUpTo: beforeFlag.utf8.count, repliesBefore: 2, perform: { await $0.setFlag(.seen, true, on: message) }),
            Conversation(
                name: "move", replies: ready + ["* OK [COPYUID 77 5 12] ok\r\n", "* 2 EXPUNGE\r\n", "A5 OK\r\n"], sent: beforeMove + moveLine,
                certainUpTo: beforeMove.utf8.count, repliesBefore: 3, perform: { await $0.move(message, to: boat) }),
            Conversation(
                name: "draft", replies: [list(), "+ go\r\n", "* 4 EXISTS\r\n", "A3 OK\r\n"],
                sent: beforeDraft + String(decoding: draft.bytes, as: UTF8.self) + "\r\n", certainUpTo: beforeDraft.utf8.count + draft.bytes.count - 1,
                repliesBefore: 2, perform: { await save(draft, to: $0) }),
        ]
    }

    /// The server closes, resets, or stops in the middle of a line after each number of replies.
    @Test(arguments: [Ending.endOfStream, .reset]) func theConnectionBreaksAtEveryStep(_ ending: Ending) async throws {
        for conversation in try Self.conversations() {
            for count in conversation.replies.indices {
                for half in ["", "*", "A4 O"] {
                    let replies = Self.login() + conversation.replies.prefix(count) + (half.isEmpty ? [] : [half])
                    let (result, sent, state) = try await Self.run(replies, then: ending, conversation.perform)
                    #expect(conversation.sent.hasPrefix(sent))
                    #expect(state == .closed)
                    if count < conversation.repliesBefore {
                        #expect(Self.reason(result) == .interrupted(.connectionLost), "\(conversation.name) \(count)")
                        #expect(sent.utf8.count <= conversation.certainUpTo)
                    } else {
                        #expect(Self.doubt(result) == .interrupted(.connectionLost), "\(conversation.name) \(count)")
                    }
                }
            }
        }
    }

    /// The connection breaks while sending, after every possible number of bytes.
    @Test func sendingBreaksAtEveryByte() async throws {
        for conversation in try Self.conversations() {
            let total = conversation.sent.utf8.count
            for count in 0...total {
                let (result, sent, state) = try await Self.run(Self.login() + conversation.replies, failAfter: count, conversation.perform)
                #expect(sent.utf8.elementsEqual(conversation.sent.utf8.prefix(count)))
                #expect((state == .closed) == (count < total))
                switch result {
                case .notDone(let failure):
                    #expect(count < conversation.certainUpTo, "\(conversation.name) \(count)")
                    #expect(failure.reason == .interrupted(.connectionLost))
                case .uncertain(let failure):
                    #expect((conversation.certainUpTo..<total).contains(count), "\(conversation.name) \(count)")
                    #expect(failure.reason == .interrupted(.connectionLost))
                case .done: #expect(count == total)
                }
            }
        }
    }

    /// Goodbye, new UIDs and nonsense in place of the answer.
    @Test func strangeAnswersLeaveItUncertain() async throws {
        for conversation in try Self.conversations() {
            for (line, error) in [
                ("* BYE [UNAVAILABLE] later\r\n", SessionError.closedByServer(.temporary)), ("* 1 FETCH (UID\r\n", .unreadable(.malformed)),
                ("+ more\r\n", .protocolViolation), ("A99 OK\r\n", .protocolViolation),
            ] {
                let (result, sent, state) = try await Self.run(
                    Self.login() + conversation.replies.prefix(conversation.repliesBefore) + [line], conversation.perform)
                #expect(Self.doubt(result) == .interrupted(error), "\(conversation.name)")
                #expect(conversation.sent.hasPrefix(sent) && sent.utf8.count > conversation.certainUpTo)
                #expect(state == .closed)
            }
        }
        let (result, _, _) = try await Self.run(Self.login() + Self.ready + ["* OK [UIDVALIDITY 10] new\r\n"]) { await $0.move(Self.message, to: Self.boat) }
        #expect(Self.doubt(result) == .interrupted(.folderRebuilt))
    }

    /// The folder's name is a literal, so the first line of the command does nothing.
    @Test func aLongFolderNameIsCertainForLonger() async throws {
        let name = String(repeating: "x", count: 600)
        let long = try FolderName(name, encoding: .modifiedUTF7)
        let replies = [Self.list(Self.folderList + "* LIST () \"/\" \(name)\r\n"), Self.select(3), Self.look(4), "+ go\r\n", "* OK [COPYUID 77 5 12]\r\nA5 OK\r\n"]
        for count in 3...5 {
            let (result, _, _) = try await Self.run(Self.login() + replies.prefix(count)) { await $0.move(Self.message, to: long) }
            switch count {
            case 3: #expect(Self.reason(result) == .interrupted(.connectionLost))
            case 4: #expect(Self.doubt(result) == .interrupted(.connectionLost))
            default: #expect(result == Self.moved(to: long))
            }
        }
    }

    /// A cancelled task still gets a result.
    @Test func aCancelledTaskGetsAResult() async throws {
        let (result, sent, _) = try await Self.run(Self.login()) { changer in
            withUnsafeCurrentTask { $0?.cancel() }
            return await changer.setFlag(.seen, true, on: Self.message)
        }
        #expect(Self.reason(result) == .interrupted(.cancelled))
        #expect(sent.isEmpty)
    }

    /// A draft that takes too long isn't completed.
    @Test func aDraftHasATimeLimit() async throws {
        let draft = try Self.draft()
        let clock = ManualClock()
        let (result, commands) = try await ScriptedServer.run([
            .send("* OK [CAPABILITY IMAP4rev1 SASL-IR AUTH=PLAIN] hello"), .expectTagged("AUTHENTICATE PLAIN AGFubkBleGFtcGxlLmNvbQBzZWNyZXQ="),
            .reply("OK [CAPABILITY IMAP4rev1] in"), .expectTagged(#"LIST "" "*""#), .send(#"* LIST (\Drafts) "/" Notes"#), .reply("OK"),
            .expectTagged(#"APPEND "Notes" (\Draft \Seen) {\#(draft.bytes.count)}"#), .send("+ go"), .expectEnd,
        ], clock: clock) { input, output in
            let client = SessionTests.TestClient(input: input, output: output, clock: clock)
            _ = try await client.logIn(SessionTests.credentials)
            return await TestChanger(client).saveDraft(draft.message) {
                clock.advance(by: .seconds(31 * 60))
                return ByteBuffer(bytes: draft.bytes)
            }
        }
        #expect(Self.reason(result) == .interrupted(.timedOut))
        #expect(commands.count == 3)
    }

    /// Nothing for agents or logs has the server's words.
    @Test func theServersWordsStayWithTheOwner() async throws {
        let (result, _) = try await Self.setSeen([Self.select(2), Self.look(3), "A4 NO [NOPERM] eve@example.com says \(String(repeating: "x", count: 600))\r\n"])
        guard case .notDone(let failure) = result else { Issue.record("\(result)"); return }
        #expect(failure.serverText?.text.hasPrefix("eve@example.com says") == true)
        #expect(failure.serverText?.text.count == 500)
        var dumped = "\(result) \(failure) \(String(reflecting: result))"
        dump(result, to: &dumped)
        #expect(!dumped.contains("eve"))
    }
}
