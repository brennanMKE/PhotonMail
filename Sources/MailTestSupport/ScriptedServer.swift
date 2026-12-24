import HTTPCore
package import HTTPTestSupport
package import MailCore
package import MailTransport

/// Plays the server's side of a mail conversation from a list of steps.
///
/// It knows lines, counted bytes and dot-ended data, and nothing else about IMAP or SMTP.
package enum ScriptedServer {
    /// One step. Text is without its CRLF.
    package enum Step: Sendable, Equatable {
        /// The client sends exactly this line.
        case expectLine(String)
        /// The client sends a tag of its choice, a space and exactly this text (IMAP). The tag is
        /// used by the next ``reply(_:)``.
        case expectTagged(String)
        /// The client sends exactly these bytes, such as an IMAP literal's contents.
        case expectBytes([UInt8])
        /// The client sends these lines and then a line with only a dot (SMTP `DATA`). Lines are
        /// compared as sent, so a leading dot appears doubled.
        case expectDotEnded([String])
        /// The client closes its side.
        case expectEnd
        /// Sends a line.
        case send(String)
        /// Sends the last captured tag, a space and this text.
        case reply(String)
        /// Sends bytes as they are.
        case sendBytes([UInt8])
        /// Waits on the test's clock.
        case wait(Duration)
        /// Closes cleanly: the client reads what was sent, then the end of the stream.
        case close
        /// Breaks the connection.
        case drop
    }

    /// The conversation didn't follow the script.
    package struct Failure: Error, Equatable, CustomStringConvertible {
        /// The step's position in the script, counted from 0. Equal to the number of steps when
        /// the client sent something after the last one.
        package var step: Int
        package var expected: String
        package var received: String
        /// Every command received before the failure.
        package var commands: [String]

        package var description: String {
            "script step \(step): expected \(expected), received \(received)"
        }
    }

    /// Runs `client` against `script` and returns its result with every command the server received.
    ///
    /// Commands are lines, counted bytes and dot-ended data, in order, as text. The script must be
    /// followed exactly: a different command, a step left over and anything extra are failures. When
    /// the server finds one it drops the connection, and its ``Failure`` is thrown rather than the
    /// error the client gets from that.
    ///
    /// ```swift
    /// let (_, commands) = try await ScriptedServer.run([
    ///     .send("* OK ready"), .expectTagged("NOOP"), .reply("OK done"),
    /// ]) { input, output in … }
    /// ```
    package static func run<Result: Sendable>(
        _ script: [Step],
        connection: TestConnection = TestConnection(),
        clock: ManualClock = ManualClock(),
        client: (
            sending MailInput<TestConnection.Client, ManualClock>,
            sending MailOutput<TestConnection.Client, ManualClock>
        ) async throws -> Result
    ) async throws -> (result: Result, commands: [String]) {
        async let server = play(script, on: connection.server, clock: clock)
        let result: Swift.Result<Result, any Error>
        do {
            result = .success(try await MailConnection.run(over: connection.client, clock: clock, client))
        } catch {
            result = .failure(error)
        }
        let commands = try await server
        return (try result.get(), commands)
    }

    /// Plays `script` on `transport` and returns the commands received. For clients that open their own
    /// connections; use ``run(_:connection:clock:client:)`` for others.
    @discardableResult
    package static func serve(_ script: [Step], on transport: InMemoryTransport, clock: ManualClock) async throws -> [String] {
        try await play(script, on: transport, clock: clock)
    }

    /// Plays `script` on `transport`, then checks that the client sends nothing more.
    private static func play(_ script: [Step], on transport: InMemoryTransport, clock: ManualClock) async throws -> [String] {
        var player = Player(transport: transport, clock: clock)
        do {
            for (index, step) in script.enumerated() {
                player.step = index
                try await player.play(step)
            }
            player.step = script.count
            try await player.expectNothingMore()
            await transport.close(.normal)
            return player.commands
        } catch {
            await transport.close(.abort)
            throw error
        }
    }
}

private struct Player {
    let transport: InMemoryTransport
    let clock: ManualClock
    var step = 0
    var commands: [String] = []

    private var reader = WireReader(limits: .init(lineLength: 1 << 16, blockSize: 1 << 30))
    private var tag = ""
    /// The script closed or dropped the connection, so nothing more can arrive.
    private var isClosed = false

    init(transport: InMemoryTransport, clock: ManualClock) {
        self.transport = transport
        self.clock = clock
    }

    mutating func play(_ step: ScriptedServer.Step) async throws {
        switch step {
        case .expectLine(let expected):
            let line = try await line(expecting: quoted(expected))
            guard line == expected else { throw failure(quoted(expected), quoted(line)) }
        case .expectTagged(let expected):
            let wanted = "a tag and " + quoted(expected)
            let line = try await line(expecting: wanted)
            let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty, parts[1] == expected else { throw failure(wanted, quoted(line)) }
            tag = String(parts[0])
        case .expectBytes(let expected):
            let wanted = "bytes " + quoted(text(expected))
            let bytes = try await bytes(expected.count, expecting: wanted)
            commands.append(text(bytes))
            guard bytes == expected else { throw failure(wanted, quoted(text(bytes))) }
        case .expectDotEnded(let expected):
            let wanted = "data " + quoted(expected.joined(separator: "\r\n"))
            var lines: [String] = []
            while let line = try await nextLine(), line != "." { lines.append(line) }
            // A stream that ends before the dot leaves nothing to tell it apart but this.
            commands.append(lines.joined(separator: "\r\n"))
            guard !hasEnded else { throw failure(wanted, "the end of the stream after \(lines.count) lines") }
            guard lines == expected else { throw failure(wanted, quoted(lines.joined(separator: "\r\n"))) }
        case .expectEnd:
            try await expectNothingMore()
        case .send(let line):
            try await transport.send(ByteBuffer(bytes: Array(line.utf8) + [0x0D, 0x0A]), endOfStream: false)
        case .reply(let line):
            precondition(!tag.isEmpty, "reply needs an earlier expectTagged")
            try await transport.send(ByteBuffer(bytes: Array("\(tag) \(line)\r\n".utf8)), endOfStream: false)
        case .sendBytes(let bytes):
            try await transport.send(ByteBuffer(bytes: bytes), endOfStream: false)
        case .wait(let duration):
            try await clock.sleep(until: clock.now.advanced(by: duration), tolerance: nil)
        case .close:
            // Half-close, so that anything the client still sends is noticed.
            try await transport.send(ByteBuffer(), endOfStream: true)
        case .drop:
            await transport.close(.abort)
            isClosed = true
        }
    }

    mutating func expectNothingMore() async throws {
        guard !isClosed, !hasEnded else { return }
        if let line = try await nextLine() {
            commands.append(line)
            throw failure("nothing more", quoted(line))
        }
        // Bytes without a line ending count too.
        let rest = reader.buffer.withReadableSpan { span in span.indices.map { span[$0] } }
        if !rest.isEmpty { throw failure("nothing more", quoted(text(rest))) }
    }

    // MARK: Reading

    private var hasEnded = false

    private mutating func line(expecting expected: String) async throws -> String {
        guard let line = try await nextLine() else { throw failure(expected, "the end of the stream") }
        commands.append(line)
        return line
    }

    /// The next line, or `nil` at the end of the stream.
    private mutating func nextLine() async throws -> String? {
        while true {
            if let line = try reader.nextLine() { return line.bytes.string(in: reader.buffer) }
            guard try await fill() else { return nil }
        }
    }

    private mutating func bytes(_ count: Int, expecting expected: String) async throws -> [UInt8] {
        var bytes: [UInt8] = []
        try reader.beginBlock(size: count)
        while reader.blockRemaining > 0 {
            if let piece = reader.nextBlockPiece() {
                reader.buffer.withSpan(of: piece) { span in for index in span.indices { bytes.append(span[index]) } }
            } else if try await !fill() {
                throw failure(expected, "the end of the stream after " + quoted(text(bytes)))
            }
        }
        return bytes
    }

    private mutating func fill() async throws -> Bool {
        guard !hasEnded else { return false }
        let transport = transport
        do {
            let count = try await reader.fill { buffer, maxLength in
                try await transport.receive(into: &buffer, maxLength: maxLength)
            }
            hasEnded = count == 0
        } catch TransportError.connectionReset {
            hasEnded = true   // the client gave up; steps that remain will report it
        }
        return !hasEnded
    }

    // MARK: Reporting

    private func failure(_ expected: String, _ received: String) -> ScriptedServer.Failure {
        ScriptedServer.Failure(step: step, expected: expected, received: received, commands: commands)
    }

    private func text(_ bytes: [UInt8]) -> String { String(decoding: bytes, as: UTF8.self) }
    private func quoted(_ text: String) -> String { text.debugDescription }
}
