import HTTPCore
import HTTPTestSupport
import MailTestSupport
import MailTransport
import Testing

@Suite(.timeLimit(.minutes(1))) struct MailConnectionTests {
    static let secure = InMemoryTransport.Configuration(info: ConnectionInfo(isSecure: true))

    static func pair(serverBuffer: Int = 64 * 1024) -> (client: InMemoryTransport, server: InMemoryTransport) {
        var server = secure
        server.bufferCapacity = serverBuffer
        server.segmentSize = min(server.segmentSize, serverBuffer)
        return InMemoryTransport.makePair(client: secure, server: server)
    }

    static func read<T, C>(_ input: MailInput<T, C>, deadline: C.Instant? = nil) async throws(MailConnectionError) -> String {
        var buffer = ByteBuffer()
        _ = try await input.receive(into: &buffer, maxLength: 1024, deadline: deadline)
        return buffer.readableView.string(in: buffer)
    }

    @Test func refusesAnInsecureTransport() async throws {
        let (client, server) = InMemoryTransport.makePair()
        await #expect(throws: MailConnectionError.notSecure) {
            try await MailConnection.run(over: client, clock: ManualClock()) { _, output in
                try await output.send(ByteBuffer("secret"))
            }
        }
        #expect(client.isClosed)
        #expect(client.sentBytes.isEmpty)
        await server.close(.abort)
    }

    @Test func carriesBytesBothWaysAndClosesAtTheEnd() async throws {
        let (client, server) = Self.pair()
        let greeting = try await MailConnection.run(over: client, clock: ManualClock()) { input, output in
            try await server.send(ByteBuffer("* OK\r\n"), endOfStream: false)
            let greeting = try await Self.read(input)
            try await output.send(ByteBuffer("a NOOP\r\n"))
            return greeting
        }
        #expect(greeting == "* OK\r\n")
        var received = ByteBuffer()
        while try await server.receive(into: &received, maxLength: 1024) > 0 {}
        #expect(received == ByteBuffer("a NOOP\r\n"))
        #expect(client.isClosed)
    }

    @Test func endOfStreamIsNotAnError() async throws {
        let (client, server) = Self.pair()
        await server.close(.normal)
        let text = try await MailConnection.run(over: client, clock: ManualClock()) { input, _ in try await Self.read(input) }
        #expect(text.isEmpty)
    }

    @Test func lostConnectionIsReported() async throws {
        let (client, server) = Self.pair()
        await server.close(.abort)
        await #expect(throws: MailConnectionError.connectionLost) {
            try await MailConnection.run(over: client, clock: ManualClock()) { input, _ in _ = try await Self.read(input) }
        }
    }

    @Test func readTimesOutAndClosesTheConnection() async throws {
        let (client, _) = Self.pair()
        let clock = ManualClock()
        try await MailConnection.run(over: client, clock: clock) { input, output in
            async let advancing: Void = {
                try await clock.waitForSleeper(within: .seconds(30))
                clock.advance(by: .seconds(30))
            }()
            await #expect(throws: MailConnectionError.timedOut) {
                _ = try await Self.read(input, deadline: clock.now.advanced(by: .seconds(30)))
            }
            try await advancing
            // Everything after a timeout fails, and says nothing was sent.
            await #expect(throws: MailSendError(reason: .timedOut, delivery: .nothingSent)) {
                try await output.send(ByteBuffer("x"))
            }
        }
    }

    @Test func writeThatStartedAndTimedOutIsUncertain() async throws {
        let (client, _) = Self.pair(serverBuffer: 4)
        let clock = ManualClock()
        try await MailConnection.run(over: client, clock: clock) { _, output in
            async let advancing: Void = {
                try await clock.waitForSleeper(within: .seconds(10))
                clock.advance(by: .seconds(10))
            }()
            // Nobody reads, so the write stops partway.
            await #expect(throws: MailSendError(reason: .timedOut, delivery: .uncertain)) {
                try await output.send(ByteBuffer("a long enough message"), deadline: clock.now.advanced(by: .seconds(10)))
            }
            try await advancing
        }
        #expect(client.isClosed)
    }

    @Test func writeWithAPassedDeadlineSendsNothing() async throws {
        let (client, _) = Self.pair()
        let clock = ManualClock()
        try await MailConnection.run(over: client, clock: clock) { _, output in
            await #expect(throws: MailSendError(reason: .timedOut, delivery: .nothingSent)) {
                try await output.send(ByteBuffer("x"), deadline: clock.now)
            }
            #expect(client.sentBytes.isEmpty)
            // The connection was not touched, so it still works.
            try await output.send(ByteBuffer("y"))
        }
        #expect(client.sentBytes == ByteBuffer("y"))
    }

    @Test func failedWriteClosesTheConnection() async throws {
        let (client, _) = Self.pair()
        client.failNextSend(with: .connectionReset)
        try await MailConnection.run(over: client, clock: ManualClock()) { _, output in
            await #expect(throws: MailSendError(reason: .connectionLost, delivery: .uncertain)) {
                try await output.send(ByteBuffer("x"))
            }
            await #expect(throws: MailSendError(reason: .connectionLost, delivery: .nothingSent)) {
                try await output.send(ByteBuffer("y"))
            }
        }
    }

    @Test func cancellationEndsAPendingRead() async throws {
        let (client, _) = Self.pair()
        let started = BoundedAsyncQueue<Void>(capacity: 1)
        await withTaskGroup(of: MailConnectionError?.self) { group in
            group.addTask {
                do {
                    try await MailConnection.run(over: client, clock: ManualClock()) { input, _ in
                        _ = started.trySend(())
                        _ = try await Self.read(input)
                    }
                    return nil
                } catch { return error as? MailConnectionError }
            }
            _ = await started.next()
            group.cancelAll()
            #expect(await group.next() == .cancelled)
        }
        #expect(client.isClosed)
    }

    /// IMAP IDLE: a read waits while another task writes DONE.
    @Test func readMayWaitWhileWriting() async throws {
        let (client, server) = Self.pair()
        let reply = try await MailConnection.run(over: client, clock: ManualClock()) { input, output in
            async let reply = Self.read(input)
            try await output.send(ByteBuffer("DONE\r\n"))
            var command = ByteBuffer()
            _ = try await server.receive(into: &command, maxLength: 64)
            #expect(command == ByteBuffer("DONE\r\n"))
            try await server.send(ByteBuffer("a OK\r\n"), endOfStream: false)
            return try await reply
        }
        #expect(reply == "a OK\r\n")
    }

    /// The earlier of two deadlines counts, even when it is set second.
    @Test func laterButEarlierDeadlineWakesTheTimer() async throws {
        let (client, _) = Self.pair(serverBuffer: 4)
        let clock = ManualClock()
        try await MailConnection.run(over: client, clock: clock) { input, output in
            async let reading: MailConnectionError? = {
                do throws(MailConnectionError) {
                    _ = try await Self.read(input, deadline: ManualClock.Instant(offset: .seconds(1000)))
                    return nil
                } catch { return error }
            }()
            try await clock.waitForSleeper(within: .seconds(1000))
            async let advancing: Void = {
                try await clock.waitForSleeper(within: .seconds(5))
                clock.advance(by: .seconds(5))
            }()
            await #expect(throws: MailSendError(reason: .timedOut, delivery: .uncertain)) {
                try await output.send(ByteBuffer("a long enough message"), deadline: ManualClock.Instant(offset: .seconds(5)))
            }
            try await advancing
            #expect(await reading == .timedOut)
        }
    }

    @Test func noDeadlineMeansNoTimer() async throws {
        let (client, server) = Self.pair()
        let clock = ManualClock()
        try await MailConnection.run(over: client, clock: clock) { input, output in
            for _ in 0..<50 {
                try await output.send(ByteBuffer("x"))
                var command = ByteBuffer()
                _ = try await server.receive(into: &command, maxLength: 1)
                try await server.send(ByteBuffer("y"), endOfStream: false)
                _ = try await Self.read(input)
            }
        }
        #expect(clock.requestedSleeps.isEmpty)
    }

    /// Many short exchanges share one sleep. A second is possible if the timer starts late.
    @Test func exchangesShareOneTimer() async throws {
        let (client, server) = Self.pair()
        let clock = ManualClock()
        try await MailConnection.run(over: client, clock: clock) { input, _ in
            for _ in 0..<50 {
                try await server.send(ByteBuffer("y"), endOfStream: false)
                _ = try await Self.read(input, deadline: clock.now.advanced(by: .seconds(60)))
            }
        }
        #expect(clock.requestedSleeps.count <= 2)
        #expect(clock.sleeperCount == 0)
    }
}
