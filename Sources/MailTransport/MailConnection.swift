package import HTTPCore
import Synchronization

/// Why a read or write on a mail connection failed.
package enum MailConnectionError: Error, Sendable, Equatable {
    /// The transport doesn't use TLS. Nothing was read or written.
    case notSecure
    /// The deadline passed.
    case timedOut
    /// The connection broke: reset, refused, or closed by this side after an earlier failure.
    case connectionLost
    /// The calling task was cancelled.
    case cancelled
}

/// A failed write, and what may have happened to its bytes.
package struct MailSendError: Error, Sendable, Equatable {
    package enum Delivery: Sendable, Equatable {
        /// None of this write's bytes left this process.
        case nothingSent
        /// Some or all of the bytes may have reached the server. Never repeat a message after this.
        case uncertain
    }

    package var reason: MailConnectionError
    package var delivery: Delivery

    package init(reason: MailConnectionError, delivery: Delivery) {
        self.reason = reason
        self.delivery = delivery
    }
}

/// Runs mail protocols over PhotonHTTP's transports, adding the rules that mail needs: TLS only,
/// deadlines, and certainty about what was sent.
package enum MailConnection {
    /// Runs `body` with the two directions of `transport`, and closes it when `body` ends.
    ///
    /// Throws ``MailConnectionError/notSecure`` and closes `transport` if it doesn't use TLS. There
    /// is no way to turn that off: a test's in-memory transport says in its `ConnectionInfo` that it
    /// is secure. Being secure means only that TLS is in use, not that the certificate was checked;
    /// that is up to whoever connects.
    ///
    /// The directions are not `Sendable`, so each has one user at a time, checked by the compiler.
    /// They are independent: one task can wait for a read while another writes, as IMAP IDLE needs.
    ///
    /// All deadlines share one timer task, which sleeps only while a deadline is set.
    package static func run<Transport: ByteStreamTransport, C: Clock, Result>(
        over transport: Transport,
        clock: C,
        isolation: isolated (any Actor)? = #isolation,
        _ body: (sending MailInput<Transport, C>, sending MailOutput<Transport, C>) async throws -> Result
    ) async throws -> Result where C.Duration == Duration {
        guard transport.info.isSecure else {
            await transport.close(.abort)
            throw MailConnectionError.notSecure
        }
        let deadlines = Deadlines(clock: clock)
        return try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                if await deadlines.waitUntilOnePasses() { await transport.close(.abort) }
            }
            defer { group.cancelAll() }
            do {
                let result = try await body(
                    MailInput(transport: transport, deadlines: deadlines),
                    MailOutput(transport: transport, deadlines: deadlines))
                await transport.close(.normal)
                return result
            } catch {
                await transport.close(.abort)
                throw error
            }
        }
    }
}

/// The receiving direction of a mail connection.
package final class MailInput<Transport: ByteStreamTransport, C: Clock> where C.Duration == Duration {
    private let transport: Transport
    private let deadlines: Deadlines<C>

    fileprivate init(transport: Transport, deadlines: Deadlines<C>) {
        self.transport = transport
        self.deadlines = deadlines
    }

    /// Appends up to `maxLength` bytes to `buffer` and returns how many, or 0 at the end of the
    /// stream.
    ///
    /// The sender is held back while nobody calls this. If `deadline` passes during the read, the
    /// connection is closed.
    package nonisolated(nonsending) func receive(
        into buffer: inout ByteBuffer, maxLength: Int, deadline: C.Instant? = nil
    ) async throws(MailConnectionError) -> Int {
        try deadlines.start(.read, deadline)
        defer { deadlines.finish(.read) }
        do {
            return try await transport.receive(into: &buffer, maxLength: maxLength)
        } catch {
            throw deadlines.reason(for: error)
        }
    }
}

/// The sending direction of a mail connection.
package final class MailOutput<Transport: ByteStreamTransport, C: Clock> where C.Duration == Duration {
    private let transport: Transport
    private let deadlines: Deadlines<C>

    fileprivate init(transport: Transport, deadlines: Deadlines<C>) {
        self.transport = transport
        self.deadlines = deadlines
    }

    /// Writes `bytes` and returns when the transport has accepted them.
    ///
    /// Returning doesn't mean the server has them: only its reply shows that. If the connection is
    /// lost before the reply, delivery is uncertain even though this call succeeded.
    ///
    /// A write that fails after it started closes the connection, because part of it may be out.
    package nonisolated(nonsending) func send(
        _ bytes: ByteBuffer, deadline: C.Instant? = nil
    ) async throws(MailSendError) {
        do throws(MailConnectionError) {
            try deadlines.start(.write, deadline)
        } catch {
            throw MailSendError(reason: error, delivery: .nothingSent)
        }
        defer { deadlines.finish(.write) }
        do {
            try await transport.send(bytes, endOfStream: false)
        } catch {
            let reason = deadlines.reason(for: error)
            deadlines.markLost()
            await transport.close(.abort)
            throw MailSendError(reason: reason, delivery: .uncertain)
        }
    }

    /// Runs `body`, which reads, and writes `bytes` at `instant` if it still runs then. Returns also whether
    /// they were written. `body` must not write.
    ///
    /// - Parameter body: can ask whether the writing has started.
    package nonisolated(nonsending) func send<Result>(
        _ bytes: ByteBuffer, at instant: C.Instant, timeout: Duration,
        during body: nonisolated(nonsending) (_ hasStarted: () -> Bool) async throws -> Result
    ) async throws -> (result: Result, isSent: Bool) {
        // Whoever sets it first decides whether they are written.
        let isDecided = Atomic(false), isStarted = Atomic(false)
        return try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { [transport, deadlines] in
                guard (try? await deadlines.clock.sleep(until: instant, tolerance: nil)) != nil else { return }
                guard isDecided.compareExchange(expected: false, desired: true, ordering: .relaxed).exchanged else { return }
                isStarted.store(true, ordering: .sequentiallyConsistent)
                do {
                    try deadlines.start(.write, deadlines.clock.now.advanced(by: timeout))
                    defer { deadlines.finish(.write) }
                    try await transport.send(bytes, endOfStream: false)
                } catch {
                    // Part of it may be out. `body` finds out when it reads.
                    deadlines.markLost()
                    await transport.close(.abort)
                }
            }
            defer { group.cancelAll() }
            let result = try await body { isStarted.load(ordering: .sequentiallyConsistent) }
            if isDecided.compareExchange(expected: false, desired: true, ordering: .relaxed).exchanged { return (result, false) }
            // Stopping it halfway would break the connection.
            try await group.waitForAll()
            return (result, true)
        }
    }

    /// Closes the connection at once, so that nothing more can be sent, such as the end of a message
    /// that turned out to be wrong.
    package nonisolated(nonsending) func abort() async {
        deadlines.markLost()
        await transport.close(.abort)
    }
}

/// The deadlines of one connection's read and write, watched by one task.
private final class Deadlines<C: Clock>: Sendable where C.Duration == Duration {
    enum Direction { case read, write }

    private struct State {
        var read: C.Instant?
        var write: C.Instant?
        /// When the timer task next looks; `nil` when it needs a deadline to be set first. Stays
        /// set when its deadline is cleared, so the next exchange doesn't wake the task again.
        var wake: C.Instant?
        var ended: MailConnectionError?

        var earliest: C.Instant? {
            switch (read, write) {
            case let (read?, write?): min(read, write)
            case let (read?, nil): read
            case let (nil, write): write
            }
        }
    }

    let clock: C
    private let state = Mutex(State())
    /// Wakes the timer task when a deadline is earlier than the one it is waiting for.
    private let changed = BoundedAsyncQueue<Void>(capacity: 1)

    init(clock: C) { self.clock = clock }

    /// Checks that an operation may start, and sets its deadline.
    func start(_ direction: Direction, _ deadline: C.Instant?) throws(MailConnectionError) {
        if Task.isCancelled { throw .cancelled }
        if let ended = state.withLock({ $0.ended }) { throw ended }
        guard let deadline else { return }
        if deadline <= clock.now { throw .timedOut }
        let isEarlier = state.withLock { state in
            switch direction {
            case .read: state.read = deadline
            case .write: state.write = deadline
            }
            if let wake = state.wake, wake <= deadline { return false }
            state.wake = deadline
            return true
        }
        if isEarlier { _ = changed.trySend(()) }
    }

    func finish(_ direction: Direction) {
        state.withLock { state in
            switch direction {
            case .read: state.read = nil
            case .write: state.write = nil
            }
        }
    }

    func markLost() {
        state.withLock { if $0.ended == nil { $0.ended = .connectionLost } }
    }

    /// What a transport's error means here.
    func reason(for error: any Error) -> MailConnectionError {
        if state.withLock({ $0.ended }) == .timedOut { return .timedOut }
        return error is CancellationError ? .cancelled : .connectionLost
    }

    /// Returns `true` when a deadline passed, or `false` when the task is cancelled.
    ///
    /// Clearing a deadline doesn't wake the task. It finds out when its sleep ends, so quick
    /// exchanges cost no extra wake-ups.
    func waitUntilOnePasses() async -> Bool {
        while !Task.isCancelled {
            _ = changed.tryNext()
            let now = clock.now
            let (passed, next) = state.withLock { state -> (Bool, C.Instant?) in
                if let earliest = state.earliest, earliest <= now {
                    state.ended = .timedOut
                    return (true, nil)
                }
                if state.wake.map({ $0 <= now }) ?? true { state.wake = state.earliest }
                return (false, state.wake)
            }
            if passed { return true }
            guard let next else {
                _ = await changed.next()
                continue
            }
            await withTaskGroup(of: Void.self) { group in
                group.addTask { [clock] in try? await clock.sleep(until: next, tolerance: nil) }
                group.addTask { [changed] in _ = await changed.next() }
                await group.next()
                group.cancelAll()
            }
        }
        return false
    }
}
