import HTTPCore
import MailCore
import MailTestSupport
import MailTransport
@testable import SMTP
import Testing

@Suite(.timeLimit(.minutes(1))) struct SubmissionTests {
    typealias TestClient = Client<TestConnection.Client, ManualClock>
    typealias Step = SubmissionResult.Step

    static let body = "Subject: hi\r\n\r\n.dot\r\nbye\r\n"
    static let offers = "250-mail.example.com\r\n250-SIZE 1000\r\n250-smtputf8\r\n250 auth LOGIN plain"

    static func envelope(to recipients: [String] = ["bob@example.com", "cat@example.com"], size: Int = body.utf8.count) -> Envelope {
        try! Envelope(sender: CommandTests.address("ann@example.com"), recipients: recipients.map(CommandTests.address), size: size)
    }

    /// The server's side when all goes well, and the step that each reply answers.
    static let replies: [(step: Step, text: String)] = [
        (.greeting, "220 mail.example.com ready"), (.hello, offers), (.login, "235 2.7.0 in"), (.sender, "250 2.1.0 ok"),
        (.recipient(0), "250 2.1.5 ok"), (.recipient(1), "250 2.1.5 ok"), (.data, "354 go on"), (.message, "250 2.0.0 queued as 7"),
    ]
    static let commands = [
        "EHLO [127.0.0.1]", "AUTH PLAIN AGFubkBleGFtcGxlLmNvbQBzZWNyZXQ=", "MAIL FROM:<ann@example.com> SIZE=26",
        "RCPT TO:<bob@example.com>", "RCPT TO:<cat@example.com>", "DATA",
    ]
    static let wholeConversation = commands.map { $0 + "\r\n" }.joined() + "Subject: hi\r\n\r\n..dot\r\nbye\r\n.\r\n"

    // MARK: A server that says everything at once

    enum Ending: CaseIterable { case endOfStream, reset }

    /// Runs a client against a server that has already sent `replies`, each to be read on its own.
    /// Nothing runs beside the client, so there are no races. Returns also what the client sent.
    static func submit(
        _ replies: [String], then ending: Ending = .endOfStream, envelope: Envelope = envelope(), body: [String] = [body],
        credentials: Credentials = CommandTests.credentials, quits: Bool = false, failAfter: Int? = nil
    ) async throws -> (result: SubmissionResult, sent: String) {
        let connection = TestConnection()
        for reply in replies { try await connection.server.send(ByteBuffer(bytes: reply.utf8), endOfStream: false) }
        try await connection.server.play([ending == .reset ? .error(.connectionReset) : .endOfStream])
        if let failAfter { connection.client.failSending(afterBytes: failAfter) }
        let clock = ManualClock()
        let result = try await MailConnection.run(over: connection.client, clock: clock) { input, output in
            let client = TestClient(input: input, output: output, clock: clock, credentials: credentials, envelope: envelope)
            var chunks = body[...]
            let result = await client.submit(maySend: { true }) { chunks.popFirst().map { ByteBuffer(bytes: $0.utf8) } }
            if quits { await client.quit() }
            let again = await client.submit(maySend: { true }) { Issue.record("asked for the message again"); return nil }
            #expect(again == result)
            return result
        }
        let sent = connection.client.base.base.sentBytes
        return (result, sent.readableView.string(in: sent))
    }

    static func lines(upTo count: Int = replies.count) -> [String] { replies.prefix(count).map { $0.text + "\r\n" } }

    static func reason(_ result: SubmissionResult) -> SubmissionResult.Reason? {
        if case .notSent(let failure) = result { failure.reason } else { nil }
    }

    /// The bytes of a message can't hold this: its own dots are doubled.
    static func hasFinalDot(_ sent: String) -> Bool { sent.utf8.elementsEqual(wholeConversation.utf8) || Array(sent.utf8).suffix(5) == Array("\r\n.\r\n".utf8)[...] }

    // MARK: Sending

    @Test func handsOverAMessage() async throws {
        let recipients = ["bob@example.com", "cat@example.com", "dan@example.com"].map { try! OutgoingMailbox(address: $0) }
        let content = Array("some bytes".utf8)
        let message = OutgoingMessage(
            from: try OutgoingMailbox(name: "Ann", address: "ann@example.com"), to: [recipients[0]], cc: [recipients[1]], bcc: [recipients[2]],
            subject: "Hi", text: ".\n..\nbye", attachments: [try OutgoingAttachment(name: "a.txt", type: "text/plain", byteCount: content.count)])
        var writer = try MessageWriter(message, stamp: MessageStamp(
            secondsSinceEpoch: 0, messageID: MessageID("<1@example.com>"), boundary: "=_b"))
        var whole = ByteBuffer()
        _ = try writer.start(into: &whole)
        try ByteBuffer(bytes: content).withReadableSpan { span throws(MessageError) in try writer.write(span, into: &whole) }
        _ = try writer.endAttachment(into: &whole)
        let bytes = whole.withReadableSpan { span in span.indices.map { span[$0] } }
        let expected = String(decoding: bytes, as: UTF8.self).split(separator: "\r\n", omittingEmptySubsequences: false).dropLast()
            .map { $0.hasPrefix(".") ? "." + $0 : String($0) }
        #expect(expected.contains("..") && expected.contains("..."))
        #expect(!expected.contains { $0.contains("dan@") })

        let envelope = try Envelope(sender: writer.envelopeSender, recipients: writer.envelopeRecipients, size: writer.size)
        let clock = ManualClock()
        let (result, commands) = try await ScriptedServer.run([
            .send("220-hello"), .send("220 ready"), .expectLine("EHLO client.example.com"), .send("250-mail"), .send("250 AUTH PLAIN"),
            .expectLine(Self.commands[1]), .send("235 in"), .expectLine("MAIL FROM:<ann@example.com>"), .send("250 ok"),
            .expectLine("RCPT TO:<bob@example.com>"), .send("250 ok"), .expectLine("RCPT TO:<cat@example.com>"), .send("251 will forward"),
            .expectLine("RCPT TO:<dan@example.com>"), .send("250 ok"), .expectLine("DATA"), .send("354 go"),
            .expectDotEnded(expected), .send("250 2.0.0 queued"), .expectLine("QUIT"), .send("221 bye"),
        ], clock: clock) { input, output in
            let client = TestClient(
                input: input, output: output, clock: clock, name: try ClientName("client.example.com"), credentials: CommandTests.credentials,
                envelope: envelope)
            var index = 0
            let result = await client.submit(maySend: { true }) {
                guard index < bytes.count else { return nil }
                defer { index += 7 }
                return ByteBuffer(bytes: bytes[index..<min(index + 7, bytes.count)])
            }
            await client.quit()
            return result
        }
        guard case .accepted(let reply) = result else { Issue.record("\(result)"); return }
        #expect((reply.code, reply.status?.description, reply.ownerText) == (250, "2.0.0", "2.0.0 queued"))
        #expect(commands.count == 9)
    }

    @Test func sendsNothingElse() async throws {
        let (result, sent) = try await Self.submit(Self.lines())
        guard case .accepted = result else { Issue.record("\(result)"); return }
        #expect(sent == Self.wholeConversation)
        let (_, polite) = try await Self.submit(Self.lines() + ["221 bye\r\n"], quits: true)
        #expect(polite == Self.wholeConversation + "QUIT\r\n")
    }

    /// A long chunk goes out in pieces of limited size.
    @Test func longMessagesGoOutInPieces() async throws {
        let line = "." + String(repeating: "x", count: 97)
        let count = 1000
        let text = String(repeating: line + "\r\n", count: count)
        let connection = TestConnection()
        let clock = ManualClock()
        let envelope = Self.envelope(to: ["bob@example.com"], size: text.utf8.count)
        let (result, _) = try await ScriptedServer.run([
            .send("220 hi"), .expectLine(Self.commands[0]), .send("250-mail\r\n250-SIZE\r\n250 AUTH PLAIN"), .expectLine(Self.commands[1]), .send("235 in"),
            .expectLine("MAIL FROM:<ann@example.com> SIZE=100000"), .send("250 ok"), .expectLine(Self.commands[3]), .send("250 ok"),
            .expectLine("DATA"), .send("354 go"), .expectDotEnded(Array(repeating: "." + line, count: count)), .send("250 ok"),
        ], connection: connection, clock: clock) { input, output in
            var chunks = [ByteBuffer(), ByteBuffer(bytes: text.utf8), ByteBuffer()][...]
            return await TestClient(input: input, output: output, clock: clock, credentials: CommandTests.credentials, envelope: envelope)
                .submit(maySend: { true }) { chunks.popFirst() }
        }
        guard case .accepted = result else { Issue.record("\(result)"); return }
        // Five commands, seven pieces of at most 16 KB, and the dot.
        #expect(connection.counts.sends == 13)
    }

    @Test func aLongPasswordWaitsForTheServer() async throws {
        let long = try Credentials(user: "ann", password: String(repeating: "p", count: 900))
        var replies = Self.lines()
        replies.insert("334 \r\n", at: 2)
        let (result, sent) = try await Self.submit(replies, credentials: long)
        guard case .accepted = result else { Issue.record("\(result)"); return }
        #expect(sent.contains("\r\nAUTH PLAIN\r\nAGFubgBw"))
        // A server that refuses the method, or answers too soon, never gets the password.
        for reply in ["504 no\r\n", "235 in\r\n"] {
            let (result, sent) = try await Self.submit(Self.lines(upTo: 2) + [reply], credentials: long)
            #expect(Self.reason(result) != nil)
            #expect(sent.hasSuffix("AUTH PLAIN\r\n"))
        }
    }

    // MARK: Certainty

    /// The server closes, resets, or stops in the middle of a line after each number of replies.
    @Test(arguments: Ending.allCases) func theConnectionBreaksAtEveryStep(_ ending: Ending) async throws {
        for count in Self.replies.indices {
            for half in ["", "2", "250-x\r\n"] where count != 6 || half != "250-x\r\n" {
                let (result, sent) = try await Self.submit(Self.lines(upTo: count) + (half.isEmpty ? [] : [half]), then: ending, quits: true)
                let lost = SubmissionResult.Interruption.connection(.connectionLost)
                if count == Self.replies.count - 1 {
                    #expect(result == .uncertain(.init(reason: lost, reply: nil)))
                    #expect(sent == Self.wholeConversation)
                } else {
                    #expect(result == .notSent(.init(reason: .interrupted(lost), reply: nil)))
                    #expect(!Self.hasFinalDot(sent))
                    if case .notSent(let failure) = result { #expect(failure.isTemporary) }
                }
            }
        }
    }

    /// The connection breaks while sending, after every possible number of bytes.
    @Test func sendingBreaksAtEveryByte() async throws {
        let total = Self.wholeConversation.utf8.count
        for count in 0...total {
            let (result, sent) = try await Self.submit(Self.lines(), failAfter: count)
            #expect(sent.utf8.elementsEqual(Self.wholeConversation.utf8.prefix(count)))
            switch result {
            case .notSent(let failure):
                #expect(count < total - 3)
                #expect(failure.reason == .interrupted(.connection(.connectionLost)))
            case .uncertain(let failure):
                #expect((total - 3..<total).contains(count))
                #expect(failure.reason == .connection(.connectionLost))
            case .accepted: #expect(count == total)
            }
        }
    }

    /// Each step refused for now, for good and with goodbye.
    @Test func theServerRefusesAtEveryStep() async throws {
        for (index, reply) in Self.replies.enumerated() {
            for code in [450, 550, 421] {
                let text = "\(code) \(code / 100).7.1 eve@example.com says no\r\n"
                let (result, sent) = try await Self.submit(Self.lines(upTo: index) + [text, "221 bye\r\n"], quits: true)
                guard case .notSent(let failure) = result else { Issue.record("\(result)"); return }
                #expect(failure.reason == .refused(reply.step, isTemporary: code < 500))
                #expect(failure.isTemporary == (code < 500))
                #expect(failure.reply?.ownerText == "\(code / 100).7.1 eve@example.com says no")
                #expect(failure.reply?.status?.subject == 7)
                #expect(sent.hasSuffix("QUIT\r\n") == (code != 421 && index > 0))
                #expect(sent.contains("bye\r\n.\r\n") == (reply.step == .message))
                // Nothing for agents or logs has the server's words.
                var dumped = "\(result) \(failure) "
                dump(result, to: &dumped)
                #expect(!dumped.contains("eve"))
            }
        }
    }

    /// Replies that don't fit. After the final dot they leave the result uncertain.
    @Test func wrongRepliesAtEveryStep() async throws {
        for (index, reply) in Self.replies.enumerated() {
            for code in [220, 221, 235, 250, 251, 252, 259, 334, 354] where !reply.text.hasPrefix("\(code)") {
                if case .recipient = reply.step, code == 251 { continue }
                let (result, sent) = try await Self.submit(Self.lines(upTo: index) + ["\(code) what\r\n"], quits: true)
                if case .uncertain(let failure) = result {
                    #expect(reply.step == .message)
                    #expect(failure.reason == .unexpectedReply)
                    #expect(failure.reply?.code == code)
                } else {
                    #expect(reply.step != .message)
                    #expect(Self.reason(result) == .interrupted(.unexpectedReply))
                    #expect(!Self.hasFinalDot(sent))
                }
                #expect(!sent.contains("QUIT"))
            }
            let (result, _) = try await Self.submit(Self.lines(upTo: index) + ["250-a\r\n550 b\r\n"])
            if reply.step == .message {
                #expect(result == .uncertain(.init(reason: .unreadable(.malformed), reply: nil)))
            } else {
                #expect(Self.reason(result) == .interrupted(.unreadable(.malformed)))
            }
        }
    }

    /// A reply that comes too soon could pass for the reply to the next command, or to the message.
    @Test func earlyRepliesStopEverything() async throws {
        for index in Self.replies.indices.dropLast() {
            let early = Self.lines(upTo: index) + [Self.replies[index].text + "\r\n" + Self.replies[index + 1].text + "\r\n"]
            let (result, sent) = try await Self.submit(early + Self.lines().dropFirst(index + 2), quits: true)
            #expect(Self.reason(result) == .interrupted(.unexpectedReply))
            #expect(!sent.contains("dot"))
        }
        // After the result it changes nothing.
        let (result, sent) = try await Self.submit(Self.lines().dropLast() + ["250 ok\r\n421 bye\r\n"], quits: true)
        guard case .accepted = result else { Issue.record("\(result)"); return }
        #expect(sent == Self.wholeConversation)
    }

    // MARK: Messages that aren't right

    static let badBodies: [([String], BodyError)] = [
        (["a\r", "\n.\r", "\nb"], .sizeMismatch), (["Subject: hi\r\n\r\nabcdefghijk"], .unfinishedLine), (["Subject: hi\r\n\r\nabcdefghij\n"], .bareLineBreak),
        (["Subject: hi\r\n\r\nabcdefghij\r"], .bareLineBreak), (["Subject: hi\r", ".\r\n"], .bareLineBreak), (["Subject: hi\r\n.", "\n"], .bareLineBreak),
        ([], .sizeMismatch), ([body, "x"], .sizeMismatch), ([body + "\r\n"], .sizeMismatch), (["Subject: é\r\n"], .notASCII),
    ]

    @Test(arguments: badBodies) func badMessagesNeverEnd(_ chunks: [String], _ error: BodyError) async throws {
        let (result, sent) = try await Self.submit(Self.lines(), body: chunks, quits: true)
        #expect(result == .notSent(.init(reason: .badMessage(error), reply: nil)))
        #expect(!Self.hasFinalDot(sent))
        #expect(!sent.contains("QUIT"))
    }

    @Test func aMissingChunkNeverEnds() async throws {
        struct Lost: Error {}
        let connection = TestConnection()
        for reply in Self.lines() { try await connection.server.send(ByteBuffer(bytes: reply.utf8), endOfStream: false) }
        let clock = ManualClock()
        let result = try await MailConnection.run(over: connection.client, clock: clock) { input, output in
            var chunks = [ByteBuffer(bytes: Self.body.utf8)][...]
            let client = TestClient(input: input, output: output, clock: clock, credentials: CommandTests.credentials, envelope: Self.envelope())
            let result = await client.submit(maySend: { true }) {
                // A second message inside the first gets nowhere.
                let inner = await client.submit(maySend: { true }) { nil }
                #expect(inner == .uncertain(.init(reason: .stillRunning, reply: nil)))
                guard let chunk = chunks.popFirst() else { throw Lost() }
                return chunk
            }
            // Closed already, not only when `run` ends.
            #expect(connection.client.base.base.isClosed)
            return result
        }
        #expect(Self.reason(result) == .messageUnavailable)
        let sent = connection.client.base.base.sentBytes
        #expect(sent.readableView.string(in: sent) == String(decoding: Self.wholeConversation.utf8.dropLast(3), as: UTF8.self))
    }

    // MARK: What the server offers

    static func offering(_ lines: String...) -> [String] {
        [Self.lines()[0], (["250-mail"] + lines.dropLast().map { "250-" + $0 } + ["250 " + lines.last!]).joined(separator: "\r\n") + "\r\n"]
    }

    /// Known before the password goes out.
    @Test func missingFeaturesStopBeforeTheLogin() async throws {
        let utf8 = Self.envelope(to: ["jürgen@example.com"])
        let cases: [([String], Envelope, SubmissionResult.Feature)] = [
            (Self.offering("SIZE 0"), Self.envelope(), .login), (Self.offering("AUTH LOGIN XPLAIN"), Self.envelope(), .login),
            (Self.offering("AUTH PLAIN", "SIZE 25"), Self.envelope(), .size(limit: 25)), (Self.offering("AUTH PLAIN", "8BITMIME"), utf8, .utf8Addresses),
        ]
        for (replies, envelope, feature) in cases {
            let (result, sent) = try await Self.submit(replies + ["221 bye\r\n"], envelope: envelope, quits: true)
            #expect(result == .notSent(.init(reason: .notSupported(feature), reply: nil)))
            #expect(sent == "EHLO [127.0.0.1]\r\nQUIT\r\n")
        }
    }

    @Test func usesWhatTheServerOffers() async throws {
        for (offer, sender) in [("SIZE 26", "<ann@example.com> SIZE=26"), ("SIZE 0", "<ann@example.com> SIZE=26"), ("SIZE x", "<ann@example.com> SIZE=26"), ("SIZES 1", "<ann@example.com>")] {
            let (_, sent) = try await Self.submit(Self.offering(offer, "AUTH PLAIN") + ["235 in\r\n"])
            #expect(sent.hasSuffix("\r\nMAIL FROM:\(sender)\r\n"))
        }
        let text = "To: jürgen@example.com\r\n"
        let (result, sent) = try await Self.submit(
            Self.lines(upTo: 5) + Self.lines().suffix(2), envelope: Self.envelope(to: ["jürgen@example.com"], size: text.utf8.count), body: [text])
        guard case .accepted = result else { Issue.record("\(result)"); return }
        #expect(sent.contains("\r\nMAIL FROM:<ann@example.com> SIZE=25 SMTPUTF8\r\nRCPT TO:<jürgen@example.com>\r\n"))
    }

    // MARK: Security

    @Test func nothingIsSentWithoutTLS() throws {
        var session = Session(isSecure: false, name: .anonymous, credentials: CommandTests.credentials, envelope: Self.envelope())
        var reader = ReplyReader()
        _ = ByteBuffer("220 hi\r\n").withReadableSpan { reader.append($0) }
        let greeting = try #require(try reader.next())
        guard case .finished(let result) = session.handle(.reply(greeting)) else { Issue.record("goes on"); return }
        #expect(Self.reason(result) == .interrupted(.connection(.notSecure)))
        if case .notSent(let failure) = result { #expect(!failure.isTemporary) }
    }

    @Test func thePasswordIsNeverShown() throws {
        let session = Session(isSecure: true, name: .anonymous, credentials: CommandTests.credentials, envelope: Self.envelope())
        let command = Command.authenticate(CommandTests.credentials)
        var shown = "\(session) \(command) \(Session.Action.send(command.pieces[0])) \(String(reflecting: session))"
        dump(session, to: &shown)
        dump(command, to: &shown)
        dump(Session.Action.send(command.pieces[0]), to: &shown)
        #expect(!shown.contains("secret") && !shown.contains("AGFub"))
    }

    @Test func serverTextHasALimit() async throws {
        let long = "550-" + String(repeating: "é", count: 400) + "\r\n550 " + String(repeating: "x", count: 400) + "\r\n"
        let (result, _) = try await Self.submit([long])
        guard case .notSent(let failure) = result else { Issue.record("\(result)"); return }
        #expect(failure.reply?.ownerText.count == 500)
    }

    // MARK: Waiting

    /// Each kind of wait has its own limit, shorter than those before it, so the test knows from the clock
    /// which one has begun.
    @Test(arguments: [(0, 100), (6, 50), (7, 20)]) func aSilentServerTimesOut(_ replies: Int, _ seconds: Int) async throws {
        let connection = TestConnection()
        for reply in Self.lines(upTo: replies) { try await connection.server.send(ByteBuffer(bytes: reply.utf8), endOfStream: false) }
        let clock = ManualClock()
        async let ended = MailConnection.run(over: connection.client, clock: clock) { input, output in
            var timeouts = SubmissionTimeouts()
            (timeouts.reply, timeouts.data, timeouts.bodyPiece, timeouts.result) = (.seconds(100), .seconds(50), .seconds(100), .seconds(20))
            var chunks = [ByteBuffer(bytes: Self.body.utf8)][...]
            return await TestClient(
                input: input, output: output, clock: clock, credentials: CommandTests.credentials, envelope: Self.envelope(), timeouts: timeouts
            ).submit(maySend: { true }) { chunks.popFirst() }
        }
        try await clock.waitForSleeper(within: .seconds(seconds))
        clock.advance(by: .seconds(seconds))
        let result = try await ended
        if replies == 7 {
            #expect(result == .uncertain(.init(reason: .connection(.timedOut), reply: nil)))
        } else {
            #expect(result == .notSent(.init(reason: .interrupted(.connection(.timedOut)), reply: nil)))
        }
    }

    /// The server stops reading in the middle of the message.
    @Test func aStuckMessageTimesOut() async throws {
        // Room for the six commands and a bit more, so that the first piece of the message is stuck.
        let connection = TestConnection(unreadLimit: 7 * 4096)
        for reply in Self.offering("AUTH PLAIN") + Self.lines().dropFirst(2) {
            try await connection.server.send(ByteBuffer(bytes: reply.utf8), endOfStream: false)
        }
        let clock = ManualClock()
        let text = String(repeating: "x\r\n", count: 100_000)
        async let ended = MailConnection.run(over: connection.client, clock: clock) { input, output in
            var timeouts = SubmissionTimeouts()
            timeouts.bodyPiece = .seconds(10)
            var chunks = [ByteBuffer(bytes: text.utf8)][...]
            return await TestClient(
                input: input, output: output, clock: clock, credentials: CommandTests.credentials, envelope: Self.envelope(size: text.utf8.count),
                timeouts: timeouts
            ).submit(maySend: { true }) { chunks.popFirst() }
        }
        try await clock.waitForSleeper(within: .seconds(10))
        clock.advance(by: .seconds(10))
        let result = try await ended
        #expect(result == .notSent(.init(reason: .interrupted(.connection(.timedOut)), reply: nil)))
    }

    /// Cancelled while the server thinks about the message.
    @Test func cancellationAfterTheDotIsUncertain() async throws {
        let connection = TestConnection()
        let clock = ManualClock()
        try await withThrowingTaskGroup(of: SubmissionResult?.self) { server in
            server.addTask {
                var script: [ScriptedServer.Step] = [.send(Self.replies[0].text)]
                for (command, reply) in zip(Self.commands, Self.replies.dropFirst()) { script += [.expectLine(command), .send(reply.text)] }
                // The only sleeper within a second is this server, so the dot has arrived.
                script += [.expectDotEnded(["Subject: hi", "", "..dot", "bye"]), .wait(.seconds(1))]
                try await ScriptedServer.serve(script, on: connection.server, clock: clock)
                return nil
            }
            try await withThrowingTaskGroup(of: SubmissionResult.self) { client in
                client.addTask {
                    try await MailConnection.run(over: connection.client, clock: clock) { input, output in
                        var chunks = [ByteBuffer(bytes: Self.body.utf8)][...]
                        return await TestClient(
                            input: input, output: output, clock: clock, credentials: CommandTests.credentials, envelope: Self.envelope()
                        ).submit(maySend: { true }) { chunks.popFirst() }
                    }
                }
                try await clock.waitForSleeper(within: .seconds(1))
                client.cancelAll()
                let result = try await client.next()
                #expect(result == .uncertain(.init(reason: .connection(.cancelled), reply: nil)))
            }
            clock.advance(by: .seconds(1))
            try await server.waitForAll()
        }
    }

    /// The transport took nothing of the dot, so the server can't have the message.
    @Test func cancellationBeforeTheDotIsCertain() async throws {
        let connection = TestConnection()
        for reply in Self.lines() { try await connection.server.send(ByteBuffer(bytes: reply.utf8), endOfStream: false) }
        let clock = ManualClock()
        async let ended = MailConnection.run(over: connection.client, clock: clock) { input, output in
            var chunks = [ByteBuffer(bytes: Self.body.utf8)][...]
            return await TestClient(input: input, output: output, clock: clock, credentials: CommandTests.credentials, envelope: Self.envelope()).submit(maySend: { true }) {
                if chunks.isEmpty { withUnsafeCurrentTask { $0?.cancel() } }
                return chunks.popFirst()
            }
        }
        let result = try await ended
        #expect(result == .notSent(.init(reason: .interrupted(.connection(.cancelled)), reply: nil)))
        let sent = connection.client.base.base.sentBytes
        #expect(sent.readableView.string(in: sent) == String(decoding: Self.wholeConversation.utf8.dropLast(3), as: UTF8.self))
    }
}

/// What a result says about the server, for the owner.
@Test(arguments: [
    (.notSent(.init(reason: .refused(.login, isTemporary: false), reply: nil)), [.loginRefused]),
    (.notSent(.init(reason: .refused(.greeting, isTemporary: true), reply: nil)), [.turnedAway]),
    (.notSent(.init(reason: .notSupported(.login), reply: nil)), [.loginNotSupported]),
    (.notSent(.init(reason: .interrupted(.connection(.timedOut)), reply: nil)), [.timedOut]),
    (.uncertain(.init(reason: .connection(.connectionLost), reply: nil)), [.connectionLost]),
    (.uncertain(.init(reason: .unexpectedReply, reply: nil)), [.unexpectedAnswer]),
    // The server works, and only this message was refused.
    (.notSent(.init(reason: .refused(.recipient(0), isTemporary: false), reply: nil)), [nil]),
    (.notSent(.init(reason: .heldBack, reply: nil)), [nil]),
    // These show nothing: PhotonMail stops, or nothing was sent.
    (.uncertain(.init(reason: .connection(.cancelled), reply: nil)), []),
    (.notSent(.init(reason: .badEnvelope(.noRecipients), reply: nil)), []),
] as [(SubmissionResult, [ConnectionProblem?])])
func whatAResultTellsAboutTheServer(result: SubmissionResult, expected: [ConnectionProblem?]) {
    var told: [ConnectionProblem?] = []
    result.tell { told.append($0) }
    #expect(told == expected)
}
