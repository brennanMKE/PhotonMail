import HTTPCore
import HTTPTestSupport
import MailCore
import MailTestSupport
import MailTransport
import Testing

/// The ways to measure the costs in docs/PLAN.md section 7.
@Suite(.timeLimit(.minutes(1))) struct EfficiencyTests {
    @Test func bytesSendsAndReceivesAreCounted() async throws {
        let connection = TestConnection()
        let (_, commands) = try await ScriptedServer.run([
            .send("* OK"), .expectTagged("NOOP"), .reply("OK done"),
        ], connection: connection) { input, output in
            var buffer = ByteBuffer()
            _ = try await input.receive(into: &buffer, maxLength: 100)
            try await output.send(ByteBuffer("a NOOP\r\n"))
            _ = try await input.receive(into: &buffer, maxLength: 100)
        }
        // One round trip.
        #expect(commands.count == 1)
        #expect(connection.counts.sends == 1)
        #expect(connection.counts.receives == 2)
        #expect(connection.counts.bytesSent == "a NOOP\r\n".utf8.count)
        #expect(connection.counts.bytesReceived == "* OK\r\na OK done\r\n".utf8.count)
    }

    /// Only what reached the peer counts, not what a fault kept back.
    @Test func faultsAreCountedAsTheyHappened() async throws {
        let connection = TestConnection()
        connection.client.failSending(afterBytes: 3)
        await #expect(throws: TransportError.connectionReset) {
            try await connection.client.send(ByteBuffer("12345"), endOfStream: false)
        }
        #expect(connection.counts.bytesSent == 3)
        #expect(connection.counts.sends == 1)
    }

    /// 4 MiB in one block pass through a reader that holds 16 KiB at most.
    @Test func aLargeBlockPassesThroughASmallBuffer() async throws {
        let size = 4 << 20
        let limits = WireReader.Limits(lineLength: 1000, blockSize: size)
        let connection = TestConnection()
        let server = connection.server
        async let sent: Void = {
            let piece = ByteBuffer(bytes: [UInt8](repeating: 0x78, count: 64 * 1024))
            for _ in 0..<size / piece.readableBytes { try await server.send(piece, endOfStream: false) }
        }()
        let (received, capacity) = try await MailConnection.run(over: connection.client, clock: ManualClock()) { input, _ in
            var reader = WireReader(limits: limits)
            try reader.beginBlock(size: size)
            var received = 0
            while received < size {
                if let piece = reader.nextBlockPiece() { received += piece.length } else {
                    _ = try await reader.fill { (buffer, space) async throws(MailConnectionError) in
                        try await input.receive(into: &buffer, maxLength: space)
                    }
                }
            }
            return (received, reader.capacity)
        }
        try await sent
        #expect(received == size)
        #expect(connection.counts.largestReceiveBuffer == capacity)
        #expect(capacity <= 16 * 1024)
    }

    /// A connection that waits for half an hour wakes at the end of it, not before, and says nothing.
    @Test func anIdleConnectionSleeps() async throws {
        let connection = TestConnection()
        let clock = ManualClock()
        let start = clock.now
        let limit = start.advanced(by: .seconds(30 * 60))
        async let ended = MailConnection.run(over: connection.client, clock: clock) { input, _ in
            var buffer = ByteBuffer()
            do throws(MailConnectionError) {
                _ = try await input.receive(into: &buffer, maxLength: 100, deadline: limit)
                return nil as MailConnectionError?
            } catch { return error }
        }
        try await clock.waitForSleeper(within: .seconds(30 * 60))
        for _ in 0..<29 {
            clock.advance(by: .seconds(60))
            try await pause()
        }
        #expect(clock.wakeUps(in: start..<limit) == 0)
        #expect(connection.counts.sends == 0)
        clock.advance(by: .seconds(60))
        #expect(try await ended == .timedOut)
    }
}
