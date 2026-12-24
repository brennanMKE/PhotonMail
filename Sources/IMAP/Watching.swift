import HTTPCore
import MailTransport
import Synchronization

package struct WatchSettings: Sendable {
    /// How long one `IDLE` lasts. It must be less than 29 minutes (RFC 2177). A shorter time finds a dead
    /// connection sooner.
    package var idleTime: Duration = .seconds(9 * 60)
    /// How often a server without `IDLE` is asked.
    package var askTime: Duration = .seconds(5 * 60)
    /// New messages are looked at only at multiples of this time, all that came since the last one together.
    package var roundTime: Duration = .seconds(10)
    /// They are handed on this long after that, however long the server took.
    package var settleTime: Duration = .seconds(2)
    /// Most messages looked at in one round. The rest waits for the next.
    package var messagesPerRound = 200
    /// The wait after a failed connection, doubled each time up to the longest.
    package var firstWait: Duration = .seconds(5)
    package var firstLoginWait: Duration = .seconds(60)
    package var longestWait: Duration = .seconds(15 * 60)
    /// A connection that lasted this long worked, so the next wait is a short one.
    package var steadyTime: Duration = .seconds(60)

    package init() {}

    func check() {
        precondition(idleTime > .zero && idleTime < .seconds(29 * 60) && askTime > .zero && askTime < .seconds(29 * 60))
        precondition(roundTime > .zero && settleTime >= .zero && settleTime < roundTime)
        precondition((1...200).contains(messagesPerRound))
    }
}

/// What ``Mailbox/watch(_:settings:receive:)`` tells.
package enum FolderNews: Sendable {
    /// Every message that arrives from now on will be told.
    case started
    /// New messages, oldest first. Nobody has checked who may know of them.
    case arrived([MessageOverview])
    /// The folder's messages have new UIDs, so what is new can't be known. Goes on with what arrives from now on.
    case rebuilt
}

extension Mailbox {
    /// Watches one folder on a connection of its own, and tells each new message once, also those that came while
    /// the connection was lost. Never changes anything: it only uses ``Command``.
    ///
    /// Returns `false` if the server doesn't open the folder, or `true` when the task was cancelled. It doesn't
    /// need ``run()``.
    ///
    /// - Parameter receive: the folder isn't watched while this runs, but nothing is missed.
    package func watch(
        _ folder: FolderName, settings: WatchSettings = WatchSettings(), receive: @escaping @Sendable (FolderNews) async -> Void
    ) async -> Bool {
        settings.check()
        var follower = FolderFollower<C>(folder: folder, settings: settings, clock: clock, receive: receive)
        var failures = 0
        while !Task.isCancelled {
            if let instant = watchGate.start(at: clock.now, settings) {
                try? await clock.sleep(until: instant, tolerance: nil)
                continue
            }
            let start = clock.now
            do {
                // First, so that nothing is connected for an account without a password.
                let credentials = try await credentials()
                let transport = try await connect()
                try await MailConnection.run(over: transport, clock: clock) { input, output in
                    let client = MailClient(input: input, output: output, clock: clock)
                    let login = try await client.logIn(credentials)
                    guard login.condition == .ok else { throw MailboxError.loginFailed(serverText: "") }
                    watchGate.loginWorked()
                    reportWatching(nil)
                    try await follower.follow(client)
                }
            } catch {
                if Task.isCancelled { break }
                switch error {
                case ReadingError.notFound: return false
                case ReadingError.refused(let reason) where !follower.hasStarted && reason != .temporary: return false
                case MailboxError.loginFailed: watchGate.loginRefused(startedAt: start, at: clock.now, settings)
                default: break
                }
                reportWatching(Self.problem(error))
            }
            if start.duration(to: clock.now) >= settings.steadyTime { failures = 0 }
            failures += 1
            try? await clock.sleep(for: min(settings.longestWait, settings.firstWait * (1 << min(failures - 1, 16))))
        }
        return true
    }
}

/// Allows a number of connections in any period.
struct StartLimit<Instant: InstantProtocol>: Sendable {
    let limit: Int
    let period: Instant.Duration
    private var starts: [Instant] = []

    init(limit: Int, period: Instant.Duration) { (self.limit, self.period) = (limit, period) }

    /// `nil` if one may start now, which counts it, or when to ask again.
    mutating func start(at now: Instant) -> Instant? {
        starts.removeAll { [period] in $0.advanced(by: period) <= now }
        if starts.count >= limit { return starts[0].advanced(by: period) }
        starts.append(now)
        return nil
    }
}

/// Holds back the connections for watching of one account, so that neither a wrong password nor an agent that
/// comes and goes leads to many logins.
final class WatchGate<Instant: InstantProtocol>: Sendable where Instant.Duration == Duration {
    /// Most connections started within ``period``.
    static var limit: Int { 10 }
    static var period: Duration { .seconds(5 * 60) }

    private struct State {
        var starts = StartLimit<Instant>(limit: limit, period: period)
        var refusals = 0
        var refusedAt: Instant?
        var closedUntil: Instant?
    }

    private let state = Mutex(State())

    /// `nil` if a connection may start now, or when to ask again.
    func start(at now: Instant, _ settings: WatchSettings) -> Instant? {
        state.withLock { state in
            if let instant = state.closedUntil, now < instant { return instant }
            if let instant = state.starts.start(at: now) { return instant }
            // Only one tries whether the login works again.
            if state.refusals > 0 { state.closedUntil = now.advanced(by: settings.firstLoginWait) }
            return nil
        }
    }

    func loginRefused(startedAt start: Instant, at now: Instant, _ settings: WatchSettings) {
        state.withLock { state in
            // Several that started together count as one.
            if let refusedAt = state.refusedAt, start <= refusedAt { return }
            state.refusals += 1
            state.refusedAt = now
            state.closedUntil = now.advanced(by: min(settings.longestWait, settings.firstLoginWait * (1 << min(state.refusals - 1, 16))))
        }
    }

    func loginWorked() {
        state.withLock { state in
            state.refusals = 0
            state.refusedAt = nil
            state.closedUntil = nil
        }
    }
}

/// Where the watching of one folder is. It outlives the connections.
private struct FolderFollower<C: Clock> where C.Duration == Duration {
    let folder: FolderName
    let settings: WatchSettings
    let clock: C
    let receive: @Sendable (FolderNews) async -> Void
    private let start: C.Instant
    /// `next` is the lowest UID that wasn't looked at. It can be one more than the highest there is.
    private var position: (uidValidity: UInt32, next: UInt64)?

    init(folder: FolderName, settings: WatchSettings, clock: C, receive: @escaping @Sendable (FolderNews) async -> Void) {
        (self.folder, self.settings, self.clock, self.receive) = (folder, settings, clock, receive)
        start = clock.now
    }

    var hasStarted: Bool { position != nil }

    /// Goes on until the connection ends, which it throws.
    nonisolated(nonsending) mutating func follow<T>(_ client: Client<T, C>) async throws {
        let open = try await client.open(folder)
        var seen = client.session.arrivals
        var hasMore = false
        if let position, position.uidValidity == open.uidValidity, open.uidNext.map({ UInt64($0) >= position.next }) ?? true {
            // Something may have come in between.
            hasMore = true
        } else {
            let isRebuilt = hasStarted
            let next = if let next = open.uidNext { UInt64(next) } else { try await client.uidAfterLast(in: folder) }
            position = (open.uidValidity, next)
            await receive(isRebuilt ? .rebuilt : .started)
        }
        var canIdle = client.session.canIdle
        while true {
            if hasMore || client.session.arrivals != seen {
                // At fixed times, so that when an agent hears of a message doesn't depend on others that it can't see.
                let round = nextRound()
                try await clock.sleep(until: round, tolerance: nil)
                seen = client.session.arrivals
                let overviews: [MessageOverview]
                (overviews, hasMore) = try await look(client)
                try await clock.sleep(until: round.advanced(by: settings.settleTime), tolerance: nil)
                if !overviews.isEmpty { await receive(.arrived(overviews)) }
            } else if canIdle {
                canIdle = try await client.idle(for: settings.idleTime, unlessAfter: seen).condition == .ok
            } else {
                try await clock.sleep(for: settings.askTime)
                _ = try await client.perform(.noop)
            }
        }
    }

    private func nextRound() -> C.Instant {
        let now = clock.now
        let count = (start.duration(to: now) / settings.roundTime).rounded(.down)
        var round = start.advanced(by: settings.roundTime * Int(count))
        while round <= now { round = round.advanced(by: settings.roundTime) }
        return round
    }

    /// The oldest messages that weren't looked at, and whether there are more.
    private nonisolated(nonsending) mutating func look<T>(_ client: Client<T, C>) async throws -> ([MessageOverview], hasMore: Bool) {
        guard let position, let next = UInt32(exactly: position.next) else { return ([], false) }
        let found = try await client.uids(from: next, in: folder, limit: settings.messagesPerRound + 1)
        let uids = found.prefix(settings.messagesPerRound)
        guard let last = uids.last else { return ([], false) }
        var overviews: [MessageOverview] = []
        // Each can take 64 KB on the way.
        for start in stride(from: 0, to: uids.count, by: 50) {
            let piece = Array(uids[start..<min(start + 50, uids.count)])
            overviews += try await client.overviews(of: piece, in: folder, uidValidity: position.uidValidity)
        }
        self.position?.next = UInt64(last) + 1
        return (overviews, found.count > uids.count)
    }
}

extension Client {
    /// The lowest UIDs from `first` on, in order.
    fileprivate nonisolated(nonsending) func uids(from first: UInt32, in folder: FolderName, limit: Int) async throws -> [UInt32] {
        var found = Set<UInt32>()
        func add(_ range: ClosedRange<UInt32>) {
            // A server may answer `1:4294967295`.
            guard range.upperBound >= first else { return }
            for uid in (max(range.lowerBound, first)...range.upperBound).prefix(limit) { found.insert(uid) }
            if found.count > 50 * limit { found = Set(found.sorted().prefix(limit)) }
        }
        try await run(.search(try SearchQuery([.uids(try UIDSet([first...UInt32.max]))]))) { delivery in
            guard case .response(let response) = delivery else { return }
            switch response.content {
            case .search(let uids): for uid in uids { add(uid...uid) }
            case .extendedSearch(let result): for range in result.all { add(range) }
            default: break
            }
        }
        return Array(found.sorted().prefix(limit))
    }

    /// For a server that doesn't say `UIDNEXT`.
    fileprivate nonisolated(nonsending) func uidAfterLast(in folder: FolderName) async throws -> UInt64 {
        UInt64(try await search([], in: folder, limit: 1).uids.first ?? 0) + 1
    }
}
