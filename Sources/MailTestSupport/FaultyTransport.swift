package import HTTPCore
package import HTTPTestSupport
import Synchronization

/// Adds the faults that `InMemoryTransport` lacks to a transport.
///
/// `InMemoryTransport` already covers a clean close (`close(.normal)`), a lost connection
/// (`close(.abort)`), a stalled peer (send it nothing) and a send that fails before it starts
/// (`failNextSend(with:)`).
package struct FaultyTransport<Base: ByteStreamTransport>: ByteStreamTransport {
    private final class State: Sendable {
        /// Bytes that may still be sent, and the error after them.
        let fault = Mutex<(remaining: Int, error: TransportError)?>(nil)
    }

    package let base: Base
    private let state = State()

    package init(_ base: Base) { self.base = base }

    /// Lets `count` more bytes reach the peer. The send that would pass them then fails with
    /// `error`, after its first bytes were accepted.
    package func failSending(afterBytes count: Int, with error: TransportError = .connectionReset) {
        precondition(count >= 0)
        state.fault.withLock { $0 = (count, error) }
    }

    package var info: ConnectionInfo { base.info }
    package var preferredTaskExecutor: (any TaskExecutor)? { base.preferredTaskExecutor }

    package func receive(into buffer: inout ByteBuffer, maxLength: Int) async throws -> Int {
        try await base.receive(into: &buffer, maxLength: maxLength)
    }

    package func send(_ bytes: ByteBuffer, endOfStream: Bool) async throws {
        let failure = state.fault.withLock { fault -> (accepted: Int, error: TransportError)? in
            guard let current = fault else { return nil }
            if bytes.readableBytes <= current.remaining {
                fault = (current.remaining - bytes.readableBytes, current.error)
                return nil
            }
            fault = (0, current.error)
            return (current.remaining, current.error)
        }
        guard let failure else { return try await base.send(bytes, endOfStream: endOfStream) }
        if failure.accepted > 0 {
            var accepted = ByteBuffer(capacity: failure.accepted)
            accepted.append(ByteView(offset: bytes.readerIndex, length: failure.accepted), from: bytes)
            try await base.send(accepted, endOfStream: false)
        }
        throw failure.error
    }

    package func sendFile(_ region: FileRegion) async throws { try await base.sendFile(region) }
    package func close(_ reason: CloseReason) async { await base.close(reason) }
}

/// The two ends of a test connection. The client's end reports itself as secure.
package struct TestConnection: Sendable {
    package typealias Client = FaultyTransport<CountingTransport<InMemoryTransport>>

    package let client: Client
    package let server: InMemoryTransport

    /// - Parameters:
    ///   - clientChunking: how the bytes the client receives are divided.
    ///   - serverChunking: how the bytes the server receives are divided.
    ///   - unreadLimit: about how many bytes the client can send before a server that isn't
    ///     reading holds it back.
    package init(
        clientChunking: InMemoryTransport.Chunking = .unlimited,
        serverChunking: InMemoryTransport.Chunking = .unlimited,
        unreadLimit: Int = 64 * 1024
    ) {
        let info = ConnectionInfo(isSecure: true)
        let pair = InMemoryTransport.makePair(
            client: .init(receiveChunking: clientChunking, info: info),
            server: .init(bufferCapacity: unreadLimit, segmentSize: min(4096, unreadLimit), receiveChunking: serverChunking, info: info))
        client = FaultyTransport(CountingTransport(pair.client))
        server = pair.server
    }

    /// What the client sent and received.
    package var counts: CountingTransport<InMemoryTransport>.Counts { client.base.counts }
}
