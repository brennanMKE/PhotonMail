import MailTestSupport
import Testing

/// What the time limit of a test does is to cancel it. Every wait must end then.
@Suite(.timeLimit(.minutes(1))) struct PauseTests {
    @Test func aLoopEndsWhenItsTestIsCancelled() async {
        await #expect(throws: CancellationError.self) {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { while true { try await pause() } }
                group.cancelAll()
                try await group.waitForAll()
            }
        }
    }

    /// Cancelled before it waits, or while it does.
    @Test(arguments: [0, 1000]) func waitingForASleeperEndsToo(turns: Int) async {
        let clock = ManualClock()
        await #expect(throws: CancellationError.self) {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await clock.waitForSleeper(within: .seconds(1)) }
                for _ in 0..<turns { await Task.yield() }
                group.cancelAll()
                try await group.waitForAll()
            }
        }
    }
}
