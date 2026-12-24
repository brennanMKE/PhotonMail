import Foundation
import HTTPCore
@testable import IMAP
import MailTransport
import Testing

/// What can be sent to a mailbox to change it, and that nothing else can.
@Suite struct ChangeCommandTests {
    static let message = MessageReference(folder: SessionTests.work, uidValidity: 9, uid: 5)
    static let done = try! FolderName("Entwürfe & \"mehr\"", encoding: .modifiedUTF7)

    static func text(_ command: ChangeCommand, _ encoder: CommandEncoder = CommandEncoder()) -> [String] {
        encoder.encode(command, number: 7).pieces.map { $0.readableView.string(in: $0) }
    }

    /// Every flag that can be made, but for the names of keywords.
    static func flags() throws -> [Flag] {
        [.seen, .flagged, .answered, try .keyword("Boat_2.x-y"), try .keyword("$Forwarded"), try .keyword("$important")]
    }

    /// One of each command, with every flag. Adding a case to `ChangeCommand` breaks this function, so that
    /// nobody adds one without looking at the tests below.
    static func examples() throws -> [(ChangeCommand, [String])] {
        var all: [(ChangeCommand, [String])] = [
            (.select(done), [#"A7 SELECT "Entw&APw-rfe &- \"mehr\"""# + "\r\n"]),
            (.look(message), ["A7 UID FETCH 5 (UID FLAGS)\r\n"]),
            (.move(message, to: done), [#"A7 UID MOVE 5 "Entw&APw-rfe &- \"mehr\"""# + "\r\n"]),
            (.addDraft(done, size: 123), [#"A7 APPEND "Entw&APw-rfe &- \"mehr\"" (\Draft \Seen) {123}"# + "\r\n"]),
        ]
        for flag in try flags() {
            all.append((.setFlag(flag, true, message), ["A7 UID STORE 5 +FLAGS (\(flag))\r\n"]))
            all.append((.setFlag(flag, false, message), ["A7 UID STORE 5 -FLAGS (\(flag))\r\n"]))
        }
        var kinds: Set<Int> = []
        for (command, _) in all {
            switch command {
            case .select: kinds.insert(0)
            case .look: kinds.insert(1)
            case .setFlag: kinds.insert(2)
            case .move: kinds.insert(3)
            case .addDraft: kinds.insert(4)
            }
        }
        #expect(kinds.count == 5)
        return all
    }

    @Test func theExactBytes() throws {
        for (command, bytes) in try Self.examples() { #expect(Self.text(command) == bytes) }
    }

    /// Nothing deletes mail, replaces flags, or makes or removes folders, whatever the encoder's settings.
    @Test func nothingDeletes() throws {
        var other = CommandEncoder()
        (other.hasShortLiterals, other.isUTF8, other.hasExtendedSearch, other.hasInitialResponse) = (true, true, true, true)
        for encoder in [CommandEncoder(), other] {
            for (command, _) in try Self.examples() {
                let text = Self.text(command, encoder).joined()
                let words = text.split(whereSeparator: \.isWhitespace)
                let name = words[1] == "UID" ? "UID \(words[2])" : String(words[1])
                #expect(["SELECT", "UID FETCH", "UID STORE", "UID MOVE", "APPEND"].contains(name))
                for word in ["EXPUNGE", "CLOSE", "DELETE", "\\Recent", "CREATE", "RENAME", "COPY", " FLAGS (\\", "BODY", "*"] {
                    #expect(!text.uppercased().contains(word.uppercased()), "\(text)")
                }
                // The server must agree before it gets a draft.
                if case .addDraft = command { #expect(!text.contains("+}")) }
                if !command.changesMail { #expect(["SELECT", "UID FETCH"].contains(name)) }
            }
        }
    }

    @Test func dangerousFlagsCannotBeMade() throws {
        for name in [
            #"\Deleted"#, #"\deleted"#, #"\Draft"#, #"\Recent"#, #"\Seen"#, #"\*"#, "*", "a b", "a)", "(a", "a\r\nA8 EXPUNGE", "a\0", "é", "{3}", "\"a\"",
            "%", "a]", "$Junk", "$NotJunk", "$MDNSent", "$Phishing", "$", "Junk", "NONJUNK", "notjunk", "a+b", "K\u{212A}",
        ] {
            #expect(throws: CommandValueError.malformed, "\(name)") { try Flag.keyword(name) }
        }
        #expect(throws: CommandValueError.empty) { try Flag.keyword("") }
        #expect(throws: CommandValueError.tooLong(limit: 64)) { try Flag.keyword(String(repeating: "a", count: 65)) }
        #expect(try Flag.keyword("Boat") == Flag.keyword("bOAT"))
    }

    @Test func aLongFolderNameWaitsForTheServer() throws {
        let long = try FolderName(String(repeating: "x", count: 600), encoding: .modifiedUTF7)
        #expect(Self.text(.move(Self.message, to: long)) == ["A7 UID MOVE 5 {600}\r\n", String(repeating: "x", count: 600) + "\r\n"])
        #expect(Self.text(.addDraft(long, size: 3)) == ["A7 APPEND {600}\r\n", String(repeating: "x", count: 600) + " (\\Draft \\Seen) {3}\r\n"])
    }

    /// Code in another module can't name a `ChangeCommand`, start one, or make a `Changer`: none of that is
    /// `package`. Only `Mailbox.change` makes a `Changer`. The compiler enforces the first part, so this
    /// checks that nobody opens it up.
    @Test func otherModulesNeedTheMailboxForChanges() throws {
        let folder = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../Sources/IMAP").standardized
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }
        #expect(files.count > 10)
        var makers: [String] = []
        for file in files {
            for line in try String(contentsOf: file, encoding: .utf8).split(separator: "\n") {
                let code = line.trimmingCharacters(in: .whitespaces)
                guard !code.hasPrefix("//") else { continue }
                if code.contains("ChangeCommand") { #expect(!code.contains("package ") && !code.contains("public "), "\(code)") }
                if code.contains("Changer(") { makers.append(file.lastPathComponent) }
                if file.lastPathComponent == "Changer.swift", code.contains("init(_ client") { #expect(code.hasPrefix("init(")) }
            }
        }
        #expect(makers == ["Mailbox.swift"])
    }

    // MARK: What the session lets through

    /// A session with `Work` open, by `EXAMINE` or `SELECT`.
    static func session(selecting: Bool) throws -> Session {
        var session = Session(isSecure: true)
        func hear(_ lines: String...) throws { for line in lines { _ = session.handle(.response(try ResponseReaderTests.response(line))) } }
        try hear("* OK [CAPABILITY IMAP4rev1] hello")
        _ = session.handle(.command(.login(SessionTests.credentials)))
        try hear("A1 OK [CAPABILITY IMAP4rev1 MOVE UNSELECT] in")
        _ = selecting ? session.start(.select(message.folder)) : session.handle(.command(.examine(message.folder)))
        try hear("* 3 EXISTS", "* OK [UIDVALIDITY 9] ok", "A2 OK opened")
        return session
    }

    static func changes(_ message: MessageReference) -> [ChangeCommand] { [.setFlag(.seen, true, message), .move(message, to: done)] }

    static func refusal(_ action: Session.Action) -> CommandRefusal? { if case .refuse(let refusal) = action { refusal } else { nil } }

    /// Changing needs `SELECT`, and reading needs `EXAMINE`.
    @Test func readingAndChangingDoNotMix() throws {
        var session = try Self.session(selecting: false)
        for change in Self.changes(Self.message) + [.look(Self.message)] { #expect(Self.refusal(session.start(change)) == .wrongState) }
        session = try Self.session(selecting: true)
        let fetch = Command.fetch(try UIDSet([5...5]), [.flags], uidValidity: 9)
        for command in [fetch, .search(try SearchQuery([]))] { #expect(Self.refusal(session.handle(.command(command))) == .wrongState) }
    }

    /// Without having just seen the message there, on this connection, no change is sent.
    @Test func aChangeNeedsALookAtTheMessage() throws {
        for change in Self.changes(Self.message) {
            var session = try Self.session(selecting: true)
            #expect(Self.refusal(session.start(change)) == .wrongState)
            _ = session.start(.look(Self.message))
            #expect(Self.refusal(session.start(change)) == .busy)
            _ = session.handle(.response(try ResponseReaderTests.response("* 1 FETCH (UID 5 FLAGS ())")))
            _ = session.handle(.response(try ResponseReaderTests.response("A3 OK")))
            for other in Self.changes(MessageReference(folder: Self.message.folder, uidValidity: 9, uid: 6)) {
                #expect(Self.refusal(session.start(other)) == .wrongState)
            }
            for other in Self.changes(MessageReference(folder: Self.message.folder, uidValidity: 8, uid: 5)) {
                #expect(Self.refusal(session.start(other)) == .folderRebuilt)
            }
            for other in Self.changes(MessageReference(folder: try FolderName("work", encoding: .utf8), uidValidity: 9, uid: 5)) {
                #expect(Self.refusal(session.start(other)) == .wrongState)
            }
            #expect(Self.refusal(session.start(.move(Self.message, to: Self.message.folder))) == .wrongState)
            guard case .send = session.start(change) else { Issue.record("refused"); return }
            #expect(session.isHandedOver)
            _ = session.handle(.response(try ResponseReaderTests.response("A4 OK")))
            // The look is used up.
            #expect(Self.refusal(session.start(change)) == .wrongState)
        }
    }

    /// Only when the transport took nothing is a change that was handed over certainly not done.
    @Test func aFailedSendIsCertainOnlyIfNothingLeft() throws {
        for (delivery, mayBeDone) in [(MailSendError.Delivery.nothingSent, false), (.uncertain, true)] {
            var session = try Self.session(selecting: true)
            _ = session.start(.look(Self.message))
            #expect(!session.isHandedOver)
            _ = session.handle(.response(try ResponseReaderTests.response("* 1 FETCH (UID 5 FLAGS ())")))
            _ = session.handle(.response(try ResponseReaderTests.response("A3 OK")))
            _ = session.start(.setFlag(.seen, true, Self.message))
            guard case .close(.timedOut) = session.handle(.sendFailed(MailSendError(reason: .timedOut, delivery: delivery))) else {
                Issue.record("not closed"); return
            }
            #expect(session.isHandedOver == mayBeDone)
        }
    }

    @Test func changesNeedALogin() throws {
        var session = Session(isSecure: true)
        #expect(Self.refusal(session.start(.select(Self.done))) == .wrongState)
        _ = session.handle(.response(try ResponseReaderTests.response("* OK [CAPABILITY IMAP4rev1] hello")))
        #expect(Self.refusal(session.start(.addDraft(Self.done, size: 1))) == .wrongState)
    }
}
