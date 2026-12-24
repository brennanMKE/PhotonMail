import HTTPCore
@testable import IMAP
import MailTestSupport
import MailTransport
import Synchronization
import Testing

/// What a watched folder told, as text.
final class News: Sendable {
    private let texts = Mutex<[String]>([])
    var all: [String] { texts.withLock { $0 } }
    func add(_ news: FolderNews) {
        texts.withLock { texts in
            switch news {
            case .started: texts.append("started")
            case .rebuilt: texts.append("rebuilt")
            case .arrived(let messages): texts.append(messages.map { "\($0.reference.uidValidity).\($0.reference.uid)" }.joined(separator: " "))
            }
        }
    }
    func wait(for count: Int) async throws { while all.count < count { try await pause() } }
}

extension ManualClock {
    /// Waits until an `IDLE` that began at `seconds` has its timer.
    func waitForIdle(from seconds: Int) async throws {
        while !requestedSleeps.contains(.init(offset: .seconds(seconds + 540))) { try await pause() }
    }

    /// Moves to `seconds` once something sleeps until then.
    func pass(to seconds: Double) async throws {
        let instant = Instant(offset: .seconds(seconds))
        while !requestedSleeps.contains(instant) { try await pause() }
        // The sleep is counted just before it begins, and one that is due when it begins returns at once.
        advance(by: now.duration(to: instant))
    }
}

@Suite(.timeLimit(.minutes(1))) struct WatchingTests {
    typealias Step = ScriptedServer.Step
    typealias TestMailbox = Mailbox<ScriptedConnector, ManualClock>

    static func login(_ capabilities: String = "IDLE") -> [Step] {
        SessionTests.login.dropLast() + [.reply("OK [CAPABILITY IMAP4rev1 ESEARCH \(capabilities)] in")]
    }
    static func open(uidValidity: Int = 9, uidNext: Int? = 40) -> [Step] {
        [.expectTagged("EXAMINE \"Work\""), .send("* 3 EXISTS"), .send("* OK [UIDVALIDITY \(uidValidity)] ok")]
            + (uidNext.map { [.send("* OK [UIDNEXT \($0)] ok")] } ?? []) + [.reply("OK [READ-ONLY] opened")]
    }
    static let idle: [Step] = [.expectTagged("IDLE"), .send("+ idling")]
    static let done: [Step] = [.expectLine("DONE"), .reply("OK")]
    static let header = "From: bob@example.com\r\n\r\n"

    /// A search from `first` on that finds `uids`, and the messages.
    static func look(from first: Int, finds uids: [Int], fetches: [Int]? = nil) -> [Step] {
        var steps: [Step] = [
            .expectTagged("UID SEARCH RETURN (COUNT ALL) UID \(first):4294967295"),
            // The other form needs the tag.
            .send("* SEARCH " + uids.map(String.init).joined(separator: " ")), .reply("OK"),
        ]
        let fetches = fetches ?? uids
        guard !fetches.isEmpty else { return steps }
        let list = fetches.count > 1 ? "\(fetches[0]):\(fetches[fetches.count - 1])" : "\(fetches[0])"
        steps.append(.expectTagged(
            "UID FETCH \(list) (UID FLAGS INTERNALDATE RFC822.SIZE BODY.PEEK[HEADER.FIELDS (\(MailClientFields.all))])"))
        for uid in fetches {
            steps.append(.send("* 1 FETCH (UID \(uid) FLAGS () RFC822.SIZE 9 BODY[HEADER.FIELDS (From)] {\(header.utf8.count)}\r\n\(header))"))
        }
        return steps + [.reply("OK")]
    }

    enum MailClientFields { static let all = Client<TestConnection.Client, ManualClock>.overviewFields.joined(separator: " ") }

    /// Watches `Work` with a server for each of `scripts`. Each one must be followed to its end.
    static func run(
        _ scripts: [[Step]], settings: WatchSettings = WatchSettings(), clock: ManualClock = ManualClock(),
        _ body: (ManualClock, News, ScriptedConnector) async throws -> Void
    ) async throws {
        let connector = ScriptedConnector(scripts.count)
        var limits = TestMailbox.Settings()
        // Not at a time that a test waits for.
        limits.connectTime = .milliseconds(30_500)
        let mailbox = TestMailbox(connector: connector, clock: clock, settings: limits) { SessionTests.credentials }
        let news = News()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (script, connection) in zip(scripts, connector.connections) {
                group.addTask {
                    do { try await ScriptedServer.serve(script, on: connection.server, clock: clock) } catch {
                        // Said at once, because `body` would wait for ever.
                        Issue.record(error)
                    }
                }
            }
            let watching = Task { await mailbox.watch(SessionTests.work, settings: settings) { news.add($0) } }
            defer { watching.cancel() }
            try await body(clock, news, connector)
            // Whatever the servers still wait for comes before this.
            watching.cancel()
            #expect(await watching.value)
            for connection in connector.connections { await connection.client.close(.abort) }
            try await group.waitForAll()
        }
        #expect(clock.sleeperCount == 0)
    }

    // MARK: Hearing

    @Test func newMailIsToldOnceAtFixedTimes() async throws {
        let script = Self.login() + Self.open() + Self.idle + [.send("* 4 EXISTS"), .send("* 5 EXISTS")] + Self.done
            + Self.look(from: 40, finds: [40, 41]) + Self.idle + [.expectEnd]
        try await Self.run([script]) { clock, news, connector in
            try await news.wait(for: 1)
            #expect(news.all == ["started"])
            try await clock.pass(to: 10)
            // Not before, however quick the server was.
            try await clock.pass(to: 12)
            try await news.wait(for: 2)
            #expect(news.all == ["started", "9.40 9.41"])
            // It idles again: the next restart is asked for.
            try await clock.waitForIdle(from: 12)
            #expect(connector.count == 1)
        }
    }

    /// News that isn't about arrivals doesn't end `IDLE` and costs no round trip.
    @Test func otherNewsIsIgnored() async throws {
        let script = Self.login() + Self.open() + Self.idle
            + [.send("* 1 FETCH (FLAGS (\\Seen))"), .send("* 2 EXPUNGE"), .send("* OK still here"), .send("* 3 EXISTS")] + Self.done
            + Self.look(from: 40, finds: [], fetches: []) + Self.idle + [.expectEnd]
        try await Self.run([script]) { clock, news, _ in
            try await clock.pass(to: 10)
            try await clock.pass(to: 12)
            try await clock.waitForIdle(from: 12)
            #expect(news.all == ["started"])
        }
    }

    @Test func idleIsStartedAgainInTime() async throws {
        #expect(WatchSettings().idleTime < .seconds(29 * 60))
        // The second time, a message comes together with the answer.
        let script = Self.login() + Self.open() + Self.idle + Self.done + Self.idle + [.expectLine("DONE"), .send("* 4 EXISTS"), .reply("OK")]
            + Self.look(from: 40, finds: [40]) + Self.idle + [.expectEnd]
        try await Self.run([script]) { clock, news, connector in
            try await clock.pass(to: 540)
            try await clock.pass(to: 1080)
            try await clock.pass(to: 1090)
            try await clock.pass(to: 1092)
            try await news.wait(for: 2)
            #expect(news.all == ["started", "9.40"] && connector.count == 1)
            try await clock.waitForIdle(from: 1092)
            // Between two restarts, a quiet folder doesn't wake.
            #expect(!clock.requestedSleeps.contains { $0.offset > .seconds(600) && $0.offset < .seconds(1080) })
        }
    }

    @Test func aServerWithoutIdleIsAskedNowAndThen() async throws {
        let script = Self.login("UNSELECT") + Self.open() + [.expectTagged("NOOP"), .reply("OK"), .expectTagged("NOOP"), .send("* 4 EXISTS"), .reply("OK")]
            + Self.look(from: 40, finds: [40]) + [.expectEnd]
        try await Self.run([script]) { clock, news, _ in
            try await clock.pass(to: 300)
            try await clock.pass(to: 600)
            try await clock.pass(to: 610)
            try await clock.pass(to: 612)
            try await news.wait(for: 2)
            #expect(news.all == ["started", "9.40"])
        }
    }

    /// One that has it but refuses it is asked instead, too.
    @Test func aRefusedIdleIsNotRepeated() async throws {
        let script = Self.login() + Self.open() + [.expectTagged("IDLE"), .reply("NO not now"), .expectTagged("NOOP"), .reply("OK"), .expectEnd]
        try await Self.run([script]) { clock, news, _ in
            try await clock.pass(to: 300)
            while !clock.requestedSleeps.contains(.init(offset: .seconds(600))) { try await pause() }
        }
    }

    /// Without `UIDNEXT`, the highest UID says where to begin.
    @Test func aServerThatDoesNotSayTheNextUID() async throws {
        let script = Self.login() + Self.open(uidNext: nil) + [.expectTagged("UID SEARCH RETURN (COUNT ALL) ALL"), .send("* SEARCH 7 20 3"), .reply("OK")]
            + Self.idle + [.send("* 4 EXISTS")] + Self.done + Self.look(from: 21, finds: [21]) + Self.idle + [.expectEnd]
        try await Self.run([script]) { clock, news, _ in
            try await clock.pass(to: 10)
            try await clock.pass(to: 12)
            try await news.wait(for: 2)
            #expect(news.all == ["started", "9.21"])
            try await clock.waitForIdle(from: 12)
        }
    }

    /// The rest waits for the next round, the oldest first, so nothing is lost and nobody has to be told how much came.
    @Test func manyMessagesAreTakenInRounds() async throws {
        var settings = WatchSettings()
        settings.messagesPerRound = 2
        // Lower UIDs than asked for aren't new, whatever the server says.
        let script = Self.login() + Self.open() + Self.idle + [.send("* 8 EXISTS")] + Self.done
            + Self.look(from: 40, finds: [39, 44, 40, 41, 42, 43], fetches: [40, 41]) + Self.look(from: 42, finds: [42, 43, 44], fetches: [42, 43])
            + Self.look(from: 44, finds: [44]) + Self.idle + [.expectEnd]
        try await Self.run([script], settings: settings) { clock, news, _ in
            for time in [10.0, 12, 20, 22, 30, 32] { try await clock.pass(to: time) }
            try await news.wait(for: 4)
            #expect(news.all == ["started", "9.40 9.41", "9.42 9.43", "9.44"])
            try await clock.waitForIdle(from: 32)
        }
    }

    /// A server may answer with a range that begins below the UID asked for, or that goes on for ever.
    @Test func aWideRangeHasNoOldMessages() async throws {
        var settings = WatchSettings()
        settings.messagesPerRound = 2
        // `A4` is the search, after the login, `EXAMINE` and `IDLE`.
        var look = Self.look(from: 40, finds: [40, 41])
        look[1] = .send("* ESEARCH (TAG \"A4\") UID ALL 1:4294967295")
        let script = Self.login() + Self.open() + Self.idle + [.send("* 4 EXISTS")] + Self.done + look
            + Self.look(from: 42, finds: []) + Self.idle + [.expectEnd]
        try await Self.run([script], settings: settings) { clock, news, _ in
            for time in [10.0, 12, 20, 22] { try await clock.pass(to: time) }
            try await clock.waitForIdle(from: 22)
            #expect(news.all == ["started", "9.40 9.41"])
        }
    }

    // MARK: Trouble

    @Test func whatCameDuringABreakIsToldOnce() async throws {
        let first = Self.login() + Self.open() + Self.idle + [.drop]
        let second = Self.login() + Self.open(uidNext: 42) + Self.look(from: 40, finds: [40, 41]) + Self.idle + [.send("* BYE too long")]
        let third = Self.login() + Self.open(uidNext: 42) + Self.look(from: 42, finds: [], fetches: []) + Self.idle + [.expectEnd]
        try await Self.run([first, second, third]) { clock, news, connector in
            try await clock.pass(to: 5)
            try await clock.pass(to: 10)
            try await clock.pass(to: 12)
            try await clock.pass(to: 22)
            try await clock.pass(to: 30)
            try await clock.pass(to: 32)
            try await clock.waitForIdle(from: 32)
            #expect(news.all == ["started", "9.40 9.41"] && connector.count == 3)
        }
    }

    @Test(arguments: [(10, 3), (9, 12)]) func aRebuiltFolderIsSaidSo(_ uidValidity: Int, _ uidNext: Int) async throws {
        let first = Self.login() + Self.open() + Self.idle + [.drop]
        let second = Self.login() + Self.open(uidValidity: uidValidity, uidNext: uidNext) + Self.idle + [.send("* 4 EXISTS")] + Self.done
            + Self.look(from: uidNext, finds: [uidNext]) + Self.idle + [.expectEnd]
        try await Self.run([first, second]) { clock, news, _ in
            try await clock.pass(to: 5)
            try await news.wait(for: 2)
            try await clock.pass(to: 10)
            try await clock.pass(to: 12)
            try await news.wait(for: 3)
            #expect(news.all == ["started", "rebuilt", "\(uidValidity).\(uidNext)"])
            try await clock.waitForIdle(from: 12)
        }
    }

    /// A server that says nothing after `DONE` is gone.
    @Test func aDeadConnectionIsReplaced() async throws {
        let first = Self.login() + Self.open() + Self.idle + [.expectLine("DONE"), .expectEnd]
        let second = Self.login() + Self.open() + Self.look(from: 40, finds: [], fetches: []) + Self.idle + [.expectEnd]
        try await Self.run([first, second]) { clock, news, connector in
            try await clock.pass(to: 540)
            try await clock.pass(to: 600)
            try await clock.pass(to: 605)
            try await clock.pass(to: 610)
            try await clock.pass(to: 612)
            try await clock.waitForIdle(from: 612)
            #expect(news.all == ["started"] && connector.count == 2)
        }
    }

    @Test func failedConnectionsWaitLongerEachTime() async throws {
        try await Self.run([]) { clock, news, connector in
            var time = 0.0
            var count = 1
            for wait in [5.0, 10, 20, 40, 80, 160, 320, 640, 900, 900] {
                time += wait
                try await clock.pass(to: time)
                count += 1
                while connector.count < count { try await pause() }
            }
            #expect(news.all.isEmpty)
        }
    }

    @Test func aFolderThatIsNotThereEndsIt() async throws {
        for answer in ["NO [NONEXISTENT] no", "NO no"] {
            let connector = ScriptedConnector(1)
            let clock = ManualClock()
            let mailbox = TestMailbox(connector: connector, clock: clock) { SessionTests.credentials }
            async let server = ScriptedServer.serve(
                Self.login() + [.expectTagged("EXAMINE \"Work\""), .reply(answer), .expectEnd], on: connector.connections[0].server, clock: clock)
            let news = News()
            #expect(await mailbox.watch(SessionTests.work) { news.add($0) } == false)
            _ = try await server
            #expect(news.all.isEmpty && connector.count == 1 && clock.sleeperCount == 0)
        }
    }

    @Test func withoutAPasswordNothingIsConnected() async throws {
        let connector = ScriptedConnector(1)
        let clock = ManualClock()
        let mailbox = TestMailbox(connector: connector, clock: clock) { throw PasswordProblem.missing }
        let watching = Task { await mailbox.watch(SessionTests.work) { _ in } }
        // The first wait after a failure.
        try await clock.pass(to: 5)
        watching.cancel()
        #expect(await watching.value)
        #expect(connector.count == 0)
    }

    // MARK: Logins

    @Test func theGateHoldsLoginsBack() {
        let gate = WatchGate<ManualClock.Instant>(), settings = WatchSettings()
        func at(_ seconds: Int) -> ManualClock.Instant { .init(offset: .seconds(seconds)) }
        // Three start together with a wrong password, which counts once.
        for _ in 0..<3 { #expect(gate.start(at: at(0), settings) == nil) }
        for _ in 0..<3 { gate.loginRefused(startedAt: at(0), at: at(1), settings) }
        #expect(gate.start(at: at(2), settings) == at(61))
        // Then only one tries.
        #expect(gate.start(at: at(61), settings) == nil)
        #expect(gate.start(at: at(61), settings) == at(121))
        gate.loginRefused(startedAt: at(61), at: at(62), settings)
        #expect(gate.start(at: at(121), settings) == at(182))
        #expect(gate.start(at: at(182), settings) == nil)
        gate.loginWorked()
        for _ in 0..<5 { #expect(gate.start(at: at(183), settings) == nil) }
        // Ten within five minutes, whoever asks for them.
        #expect(gate.start(at: at(184), settings) == at(300))
        #expect(gate.start(at: at(300), settings) == nil)
    }

    // MARK: The session

    @Test func idleNeedsAFolderThatIsOpenAndTheServer() async throws {
        _ = try await SessionTests.run(Self.login()) { client in
            _ = try await client.logIn(SessionTests.credentials)
            await #expect(throws: CommandRefusal.wrongState) { _ = try await client.idle(for: .seconds(9), unlessAfter: 0) }
        }
        _ = try await SessionTests.run(SessionTests.open) { client in
            _ = try await client.logIn(SessionTests.credentials)
            _ = try await client.open(SessionTests.work)
            await #expect(throws: CommandRefusal.notSupported) { _ = try await client.idle(for: .seconds(9), unlessAfter: 0) }
        }
        // More `+` than there were questions, and an end that wasn't asked for.
        for answer: Step in [.send("+ again"), .reply("OK bored")] {
            _ = try await SessionTests.run(Self.login() + Self.open() + Self.idle + [answer, .expectEnd]) { client in
                _ = try await client.logIn(SessionTests.credentials)
                _ = try await client.open(SessionTests.work)
                await #expect(throws: SessionError.protocolViolation) { _ = try await client.idle(for: .seconds(9), unlessAfter: 0) }
                #expect(client.session.state == .closed && !client.session.isIdling)
            }
        }
    }

    /// What came before `IDLE` isn't slept through.
    @Test func newsBeforeIdleEndsItAtOnce() async throws {
        let script = Self.login() + Self.open() + [.expectTagged("NOOP"), .send("* 4 EXISTS"), .reply("OK")] + Self.idle + Self.done
        _ = try await SessionTests.run(script) { client in
            _ = try await client.logIn(SessionTests.credentials)
            _ = try await client.open(SessionTests.work)
            _ = try await client.perform(.noop)
            #expect(client.session.arrivals == 1)
            #expect(try await client.idle(for: .seconds(9), unlessAfter: 0).condition == .ok)
        }
    }
}

/// Lets others go on. A test that waits for ever ends at its time limit.
private func pause() async throws {
    try Task.checkCancellation()
    await Task.yield()
}
