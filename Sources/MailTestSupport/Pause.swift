/// One turn of a loop that waits for something: `while !isReady { try await pause() }`.
///
/// Use it instead of `Task.yield()`. It throws when the test's time limit is over, so the test fails. A loop that only yields
/// doesn't notice, and goes on forever on a full core. `scripts/check_rules.py` finds those.
package func pause() async throws {
    try Task.checkCancellation()
    await Task.yield()
}
