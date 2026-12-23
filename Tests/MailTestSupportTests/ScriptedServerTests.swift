import HTTPCore
import HTTPTestSupport
import MailCore
import MailTestSupport
import MailTransport
import Testing

@Suite(.timeLimit(.minutes(1))) struct ScriptedServerTests {
    typealias Input = MailInput<FaultyTransport<InMemoryTransport>, ManualClock>
    typealias Output = MailOutput<FaultyTransport<InMemoryTransport>, ManualClock>

    /// Reads lines for the small hand-written clients below.
    struct Lines {
        var reader = WireReader(limits: .init(lineLength: 1000, blockSize: 1000))

        /// The next line, or `nil` at the end of the stream.
        mutating func next(from input: Input) async throws -> String? {
            while true {
                if let line = try reader.nextLine() { return line.bytes.string(in: reader.buffer) }
                let count = try await reader.fill { buffer, maxLength in
                    try await input.receive(into: &buffer, maxLength: maxLength)
                }
                if count == 0 { return nil }
            }
        }

        mutating func block(_ size: Int, from input: Input) async throws -> String {
            var text = ""
            try reader.beginBlock(size: size)
            while reader.blockRemaining > 0 {
                if let piece = reader.nextBlockPiece() { text += piece.string(in: reader.buffer); continue }
                _ = try await reader.fill { buffer, maxLength in
                    try await input.receive(into: &buffer, maxLength: maxLength)
                }
            }
            return text
        }
    }

    static func send(_ text: String, to output: Output) async throws {
        try await output.send(ByteBuffer(bytes: Array(text.utf8)))
    }

    /// Runs a client that sends `text` and closes, and returns the script's failure.
    static func failure(_ script: [ScriptedServer.Step], sending text: String) async -> ScriptedServer.Failure? {
        do {
            _ = try await ScriptedServer.run(script) { _, output in try await send(text, to: output) }
            return nil
        } catch { return error as? ScriptedServer.Failure }
    }

    @Test(arguments: [InMemoryTransport.Chunking.unlimited, .bytewise])
    func imapExchangeWithLiteralsBothWays(chunking: InMemoryTransport.Chunking) async throws {
        let (body, commands) = try await ScriptedServer.run([
            .send("* OK ready"),
            .expectTagged("FETCH 1 BODY.PEEK[TEXT]"),
            .send("* 1 FETCH (BODY[TEXT] {7}"), .sendBytes(Array("a\r\nb\r\nc".utf8)), .send(")"),
            .reply("OK done"),
            .expectTagged("APPEND Drafts {5}"),
            .send("+ go ahead"),
            .expectBytes(Array("draft".utf8)), .expectLine(""),
            .reply("OK saved"),
        ], connection: TestConnection(clientChunking: chunking, serverChunking: chunking)) { input, output in
            var lines = Lines()
            #expect(try await lines.next(from: input) == "* OK ready")
            try await Self.send("x7 FETCH 1 BODY.PEEK[TEXT]\r\n", to: output)
            #expect(try await lines.next(from: input) == "* 1 FETCH (BODY[TEXT] {7}")
            let body = try await lines.block(7, from: input)
            #expect(try await lines.next(from: input) == ")")
            #expect(try await lines.next(from: input) == "x7 OK done")
            try await Self.send("x8 APPEND Drafts {5}\r\n", to: output)
            #expect(try await lines.next(from: input) == "+ go ahead")
            try await Self.send("draft\r\n", to: output)
            #expect(try await lines.next(from: input) == "x8 OK saved")
            return body
        }
        #expect(body == "a\r\nb\r\nc")
        #expect(commands == ["x7 FETCH 1 BODY.PEEK[TEXT]", "x8 APPEND Drafts {5}", "draft", ""])
    }

    @Test func smtpExchangeWithData() async throws {
        let (_, commands) = try await ScriptedServer.run([
            .send("220 mail.example.com"),
            .expectLine("DATA"), .send("354 go ahead"),
            .expectDotEnded(["Subject: hi", "", "..dot"]), .send("250 queued"),
            .expectLine("QUIT"), .send("221 bye"), .close,
        ]) { input, output in
            var lines = Lines()
            _ = try await lines.next(from: input)
            try await Self.send("DATA\r\n", to: output)
            _ = try await lines.next(from: input)
            try await Self.send("Subject: hi\r\n\r\n..dot\r\n.\r\n", to: output)
            #expect(try await lines.next(from: input) == "250 queued")
            try await Self.send("QUIT\r\n", to: output)
            #expect(try await lines.next(from: input) == "221 bye")
            let end = try await lines.next(from: input)
            #expect(end == nil)
        }
        #expect(commands == ["DATA", "Subject: hi\r\n\r\n..dot", "QUIT"])
    }

    @Test func unexpectedCommandFails() async {
        let failure = await Self.failure([.expectTagged("NOOP"), .expectTagged("LOGOUT")], sending: "a NOOP\r\nb DELETE Inbox\r\n")
        #expect(failure?.step == 1)
        #expect(failure?.expected == #"a tag and "LOGOUT""#)
        #expect(failure?.received == #""b DELETE Inbox""#)
        #expect(failure?.commands == ["a NOOP", "b DELETE Inbox"])
        #expect(failure?.description == #"script step 1: expected a tag and "LOGOUT", received "b DELETE Inbox""#)
    }

    @Test(arguments: [
        ([ScriptedServer.Step.expectLine("A"), .expectLine("B")], "A\r\n", 1, "the end of the stream"),
        ([.expectLine("A")], "A\r\nB\r\n", 1, #""B""#),
        ([.expectLine("A")], "A\r\nB", 1, #""B""#),
        ([.expectEnd], "A\r\n", 0, #""A""#),
        ([.expectBytes([65, 66, 67])], "AB", 0, #"the end of the stream after "AB""#),
        ([.expectBytes([65, 66])], "AC", 0, #""AC""#),
        ([.expectDotEnded(["A"])], "A\r\n", 0, "the end of the stream after 1 lines"),
        ([.expectDotEnded(["A"])], "B\r\n.\r\n", 0, #""B""#),
        ([.expectTagged("NOOP")], "NOOP\r\n", 0, #""NOOP""#),
    ])
    func scriptMustBeFollowedExactly(script: [ScriptedServer.Step], sent: String, step: Int, received: String) async {
        let failure = await Self.failure(script, sending: sent)
        #expect(failure?.step == step)
        #expect(failure?.received == received)
    }

    @Test func clientWaitingAfterAFailureIsReleased() async {
        await #expect(throws: ScriptedServer.Failure.self) {
            _ = try await ScriptedServer.run([.expectLine("A"), .send("ok")]) { input, output in
                try await Self.send("B\r\n", to: output)
                var lines = Lines()
                _ = try await lines.next(from: input)
            }
        }
    }

    @Test func clientErrorIsThrownWhenTheScriptWasFollowed() async {
        await #expect(throws: MailConnectionError.connectionLost) {
            _ = try await ScriptedServer.run([.expectLine("A"), .drop]) { input, output in
                try await Self.send("A\r\n", to: output)
                var lines = Lines()
                _ = try await lines.next(from: input)
            }
        }
    }

    @Test func waitUsesTheTestClock() async throws {
        let clock = ManualClock()
        _ = try await ScriptedServer.run([.wait(.seconds(600)), .send("late")], clock: clock) { input, _ in
            await clock.waitForSleeper(within: .seconds(600))
            clock.advance(by: .seconds(600))
            var lines = Lines()
            let line = try await lines.next(from: input)
            #expect(line == "late")
        }
    }
}
