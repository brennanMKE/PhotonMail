import Synchronization

/// A clock that moves only when a test advances it, so timeouts are tested without waiting.
package final class ManualClock: Clock, Sendable {
    package struct Instant: InstantProtocol, Sendable {
        package var offset: Duration

        package init(offset: Duration) { self.offset = offset }

        package func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        package func duration(to other: Instant) -> Duration { other.offset - offset }
        package static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
    }

    private struct State {
        var now = Instant(offset: .zero)
        var nextID = 0
        var sleepers: [Int: (deadline: Instant, continuation: CheckedContinuation<Void, any Error>)] = [:]
        var waiters: [(id: Int, until: Instant, continuation: CheckedContinuation<Void, any Error>)] = []
        var requested: [Instant] = []
    }

    private let state = Mutex(State())

    package init() {}

    package var now: Instant { state.withLock { $0.now } }
    package var minimumResolution: Duration { .nanoseconds(1) }

    /// The deadline of every sleep asked for so far, in order.
    package var requestedSleeps: [Instant] { state.withLock { $0.requested } }
    /// How many times the code under test asked to be woken in `period`, counting sleeps that were
    /// cancelled before that. An idle connection should ask rarely.
    package func wakeUps(in period: Range<Instant>) -> Int {
        requestedSleeps.count { period.contains($0) }
    }
    /// How many tasks are sleeping now.
    package var sleeperCount: Int { state.withLock { $0.sleepers.count } }

    package func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        let id = state.withLock { state in
            state.nextID += 1
            state.requested.append(deadline)
            return state.nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let (due, waiters) = state.withLock { state -> (Bool, [CheckedContinuation<Void, any Error>]) in
                    // Checked under the lock, so a cancellation can't slip in between.
                    if Task.isCancelled || deadline <= state.now { return (true, []) }
                    state.sleepers[id] = (deadline, continuation)
                    let ready = state.waiters.filter { deadline <= $0.until }.map(\.continuation)
                    state.waiters.removeAll { deadline <= $0.until }
                    return (false, ready)
                }
                for waiter in waiters { waiter.resume() }
                if due {
                    continuation.resume(with: Result { try Task.checkCancellation() })
                }
            }
        } onCancel: {
            state.withLock { $0.sleepers.removeValue(forKey: id)?.continuation }?
                .resume(throwing: CancellationError())
        }
    }

    /// Moves the clock forward and wakes every sleeper that is due.
    package func advance(by duration: Duration) {
        let due = state.withLock { state in
            state.now = state.now.advanced(by: duration)
            let now = state.now
            let due = state.sleepers.filter { $0.value.deadline <= now }.sorted { $0.value.deadline < $1.value.deadline }
            for (id, _) in due { state.sleepers[id] = nil }
            return due.map(\.value.continuation)
        }
        for continuation in due { continuation.resume() }
    }

    /// Waits until some task sleeps with a deadline no later than `duration` from now.
    ///
    /// Call it before ``advance(by:)``, so the clock doesn't move before the code under test has
    /// started its timer. If the sleeper never comes, it throws when the test's time limit is over.
    package func waitForSleeper(within duration: Duration) async throws {
        let id = state.withLock { state in
            state.nextID += 1
            return state.nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let isOver = state.withLock { state in
                    let until = state.now.advanced(by: duration)
                    // Checked under the lock, so a cancellation can't slip in between.
                    if Task.isCancelled || state.sleepers.values.contains(where: { $0.deadline <= until }) { return true }
                    state.waiters.append((id, until, continuation))
                    return false
                }
                if isOver { continuation.resume(with: Result { try Task.checkCancellation() }) }
            }
        } onCancel: {
            state.withLock { state in
                state.waiters.firstIndex { $0.id == id }.map { state.waiters.remove(at: $0).continuation }
            }?.resume(throwing: CancellationError())
        }
    }
}
