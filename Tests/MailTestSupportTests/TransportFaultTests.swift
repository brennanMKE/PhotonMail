import HTTPCore
import HTTPTestSupport
import MailTestSupport
import MailTransport
import Testing

/// Each fault reaches the caller as its own outcome (#0006).
@Suite(.timeLimit(.minutes(1))) struct TransportFaultTests {
    /// Reads once from a connection and returns the text, or the error.
    static func readOnce(_ connection: TestConnection, clock: ManualClock = ManualClock(), timeout: Duration? = nil) async -> Result<String, MailConnectionError> {
        do {
            return .success(try await MailConnection.run(over: connection.client, clock: clock) { input, _ in
                var buffer = ByteBuffer()
                _ = try await input.receive(into: &buffer, maxLength: 64, deadline: timeout.map { clock.now.advanced(by: $0) })
                return buffer.readableView.string(in: buffer)
            })
        } catch { return .failure(error as! MailConnectionError) }
    }

    @Test func cleanClose() async {
        let connection = TestConnection()
        await connection.server.close(.normal)
        #expect(await Self.readOnce(connection) == .success(""))
    }

    @Test func lostConnection() async {
        let connection = TestConnection()
        await connection.server.close(.abort)
        #expect(await Self.readOnce(connection) == .failure(.connectionLost))
    }

    @Test func stalledPeer() async throws {
        let connection = TestConnection()
        let clock = ManualClock()
        async let result = Self.readOnce(connection, clock: clock, timeout: .seconds(300))
        try await clock.waitForSleeper(within: .seconds(300))
        clock.advance(by: .seconds(300))
        #expect(await result == .failure(.timedOut))
    }

    @Test func cancelledRead() async {
        let connection = TestConnection()
        await withTaskGroup(of: Result<String, MailConnectionError>.self) { group in
            group.addTask { await Self.readOnce(connection) }
            group.cancelAll()
            #expect(await group.next() == .failure(.cancelled))
        }
        #expect(connection.client.base.base.isClosed)
    }

    @Test(arguments: [0, 1, 5])
    func writeFailsPartway(accepted: Int) async throws {
        let connection = TestConnection()
        connection.client.failSending(afterBytes: accepted + 4)
        try await MailConnection.run(over: connection.client, clock: ManualClock()) { _, output in
            try await output.send(ByteBuffer("NOOP"))
            await #expect(throws: MailSendError(reason: .connectionLost, delivery: .uncertain)) {
                try await output.send(ByteBuffer("message"))
            }
        }
        #expect(connection.client.base.base.sentBytes.readableBytes == accepted + 4)
    }

    @Test func readsAreDividedAsAsked() async throws {
        let connection = TestConnection(clientChunking: .bytewise)
        try await connection.server.send(ByteBuffer("abc"), endOfStream: true)
        let sizes = try await MailConnection.run(over: connection.client, clock: ManualClock()) { input, _ in
            var buffer = ByteBuffer()
            var sizes: [Int] = []
            while true {
                let count = try await input.receive(into: &buffer, maxLength: 64)
                if count == 0 { return sizes }
                sizes.append(count)
            }
        }
        #expect(sizes == [1, 1, 1])
    }
}
