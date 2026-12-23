package import HTTPCore
import Synchronization

/// Counts what passes through a transport, so a test can set a limit on it.
package struct CountingTransport<Base: ByteStreamTransport>: ByteStreamTransport {
    package struct Counts: Sendable, Equatable {
        /// Sends and receives that succeeded. A receive at the end of the stream counts too.
        package var sends = 0
        package var receives = 0
        package var bytesSent = 0
        package var bytesReceived = 0
        /// Capacity of the largest buffer that was given for receiving.
        package var largestReceiveBuffer = 0
    }

    private final class State: Sendable { let counts = Mutex(Counts()) }

    package let base: Base
    private let state = State()

    package init(_ base: Base) { self.base = base }

    /// The counts so far.
    package var counts: Counts { state.counts.withLock { $0 } }

    package var info: ConnectionInfo { base.info }
    package var preferredTaskExecutor: (any TaskExecutor)? { base.preferredTaskExecutor }

    package func receive(into buffer: inout ByteBuffer, maxLength: Int) async throws -> Int {
        let count = try await base.receive(into: &buffer, maxLength: maxLength)
        let capacity = buffer.capacity
        state.counts.withLock {
            $0.receives += 1
            $0.bytesReceived += count
            $0.largestReceiveBuffer = max($0.largestReceiveBuffer, capacity)
        }
        return count
    }

    package func send(_ bytes: ByteBuffer, endOfStream: Bool) async throws {
        try await base.send(bytes, endOfStream: endOfStream)
        state.counts.withLock {
            $0.sends += 1
            $0.bytesSent += bytes.readableBytes
        }
    }

    package func sendFile(_ region: FileRegion) async throws {
        try await base.sendFile(region)
        state.counts.withLock {
            $0.sends += 1
            $0.bytesSent += Int(region.length)
        }
    }

    package func close(_ reason: CloseReason) async { await base.close(reason) }
}
