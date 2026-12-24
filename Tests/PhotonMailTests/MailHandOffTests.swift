import MailTestSupport
import Synchronization
import Testing
@testable import PhotonMail

/// Calling these from a function that isn't `async` shows that a request never suspends.
private func requestsDoNotSuspend(_ handOff: FakeHandOff) throws {
    let id = try handOff.submit(.read("x"), from: alice, to: work)
    _ = try handOff.openStream(for: alice, on: work)
    _ = handOff.result(of: id, for: alice, in: work)
}

@Suite(.timeLimit(.minutes(1))) struct MailHandOffTests {
    // MARK: Results

    @Test func outcomeArrivesAsAnEventAndCanBeFetched() async throws {
        try await Fixture.run { fixture in
            let stream = try await fixture.openStream()
            for (command, expected) in [
                ("x", "did x"), ("refuse", "not done: refused(\"not allowed\")"),
                ("fail", "failed: lost connection"), ("large", "done, reply too large"),
            ] {
                let id = try fixture.submit(.change(command))
                #expect(await stream.outcome(of: id) == expected)
                #expect(fixture.result(id) == expected)
            }
            try requestsDoNotSuspend(fixture.handOff)
        }
    }

    @Test func anotherAgentCannotTellThatAResultExists() async throws {
        try await Fixture.run { fixture in
            let (mine, theirs) = (try await fixture.openStream(), try await fixture.openStream(for: bob))
            let id = try fixture.submit(.read("private"), key: "k")
            #expect(await mine.outcome(of: id) == "did private")
            #expect(fixture.result(id, for: bob) == nil)
            #expect(fixture.result(.random(), for: bob) == nil)
            #expect(text(fixture.handOff.result(of: id, for: alice, in: home)) == nil)
            // The same agent with a new token still owns it.
            #expect(fixture.result(id, for: Agent(id: alice.id, tokenID: "a2")) == "did private")

            // The same key from another agent is another operation, and only its owner hears of it.
            let other = try fixture.submit(.read("other"), key: "k", from: bob)
            #expect(other != id)
            #expect(await theirs.outcome(of: other) == "did other")
        }
    }

    @Test func resultsExpire() async throws {
        var limits = HandOffLimits()
        limits.resultLifetime = .seconds(60)
        try await Fixture.run(limits: limits) { fixture in
            let store = try #require(fixture.handOff.accounts[work]).store
            let stream = try await fixture.openStream()
            let id = try fixture.submit(.change("x"), key: "k")
            #expect(await stream.outcome(of: id) == "did x")
            await fixture.clock.waitForSleeper(within: .seconds(60))
            fixture.clock.advance(by: .seconds(59))
            #expect(fixture.result(id) == "did x")
            fixture.clock.advance(by: .seconds(1))
            #expect(fixture.result(id) == nil)
            // Its memory is freed without another request.
            while store.counts.results > 0 { await Task.yield() }
            #expect(store.counts.agents == 0)
            // The key was forgotten with it.
            #expect(try fixture.submit(.change("x"), key: "k") == id)
            #expect(await stream.outcome(of: id) == "did x")
            #expect(fixture.worker.started == ["x", "x"])
        }
    }

    @Test func eachAgentKeepsALimitedNumberOfResults() async throws {
        var limits = HandOffLimits()
        limits.resultsPerAgent = 3
        try await Fixture.run(limits: limits) { fixture in
            let (mine, theirs) = (try await fixture.openStream(), try await fixture.openStream(for: bob))
            let change = try fixture.submit(.change("change"), key: "k")
            #expect(await mine.outcome(of: change) == "did change")
            let other = try fixture.submit(.read("other"), from: bob)
            #expect(await theirs.outcome(of: other) == "did other")
            var reads: [OperationID] = []
            for n in 1...10 {
                reads.append(try fixture.submit(.read("\(n)")))
                #expect(await mine.outcome(of: reads[n - 1]) == "did \(n)")
            }
            #expect(reads.map { fixture.result($0) } == [String?](repeating: nil, count: 8) + ["did 9", "did 10"])
            // Reads go before changes, and one agent's results don't push out another's.
            #expect(fixture.result(change) == "did change")
            #expect(fixture.result(other, for: bob) == "did other")
        }
    }

    @Test func eachAgentKeepsALimitedSizeOfResults() async throws {
        var limits = HandOffLimits()
        limits.commandBytes = 100
        limits.replyBytes = 100
        limits.resultBytesPerAgent = 250
        try await Fixture.run(limits: limits) { fixture in
            let stream = try await fixture.openStream()
            var ids: [OperationID] = []
            for n in 1...3 {
                let id = try fixture.submit(FakeCommand(text: "\(n)", byteCount: 100))
                #expect(await stream.outcome(of: id) == "did \(n)")
                ids.append(id)
            }
            #expect(ids.map { fixture.result($0) } == [nil, "did 2", "did 3"])
        }
    }

    // MARK: Keys

    @Test func sameKeyRunsOnce() async throws {
        try await Fixture.run { fixture in
            let stream = try await fixture.openStream()
            let command = FakeCommand.change("x", stalls: true)
            let id = try fixture.submit(command, key: "k")
            #expect(await fixture.worker.nextStart() == "x")
            // While it runs, while another waits, and after it finished.
            #expect(try fixture.submit(command, key: "k") == id)
            let second = try fixture.submit(.change("y"), key: "l")
            #expect(try fixture.submit(.change("y"), key: "l") == second)
            while fixture.places > 1 { await Task.yield() }
            fixture.worker.release()
            #expect(await stream.outcome(of: id) == "did x")
            #expect(await stream.outcome(of: second) == "did y")
            #expect(try fixture.submit(command, key: "k") == id)
            #expect(await stream.outcome(of: id) == "did x")
            #expect(fixture.worker.started == ["x", "y"])
        }
    }

    @Test func sameKeyWithAnotherCommandIsAnError() async throws {
        try await Fixture.run { fixture in
            let stream = try await fixture.openStream()
            func expectKeyReused(_ id: OperationID) async throws {
                #expect(try fixture.submit(.change("other"), key: "k") == id)
                guard case .keyReused(id) = await stream.next() else {
                    Issue.record("expected keyReused")
                    return
                }
            }
            let id = try fixture.submit(.change("x", stalls: true), key: "k")
            #expect(await fixture.worker.nextStart() == "x")
            try await expectKeyReused(id)
            fixture.worker.release()
            #expect(await stream.outcome(of: id) == "did x")
            try await expectKeyReused(id)
            #expect(fixture.result(id) == "did x")
            #expect(fixture.worker.started == ["x"])
        }
    }

    @Test func withoutAKeyEveryCommandIsNew() async throws {
        try await Fixture.run { fixture in
            let stream = try await fixture.openStream()
            let ids = [try fixture.submit(.change("x")), try fixture.submit(.change("x"))]
            #expect(ids[0] != ids[1])
            for id in ids { #expect(await stream.outcome(of: id) == "did x") }
        }
    }

    @Test func aCommandThatWasNotDoneCanBeRepeated() async throws {
        try await Fixture.run { fixture in
            let stream = try await fixture.openStream()
            let id = try fixture.submit(.change("refuse"), key: "k")
            #expect(await stream.outcome(of: id) == "not done: refused(\"not allowed\")")
            #expect(try fixture.submit(.change("x"), key: "k") == id)
            #expect(await stream.outcome(of: id) == "did x")
            #expect(fixture.result(id) == "did x")
        }
    }

    // MARK: Refusals

    @Test func stalledWorkerDoesNotHoldUpRequests() async throws {
        var limits = HandOffLimits()
        limits.places = 10
        limits.placesPerAgent = 6
        try await Fixture.run(limits: limits) { fixture in
            _ = try fixture.submit(.change("stalled", stalls: true))
            #expect(await fixture.worker.nextStart() == "stalled")
            for n in 1...6 { _ = try fixture.submit(.change("\(n)")) }
            // One agent can't take every place.
            #expect(throws: HandOffRefusal.agentLimit) { try fixture.submit(.change("7")) }
            for n in 1...4 { _ = try fixture.submit(.change("b\(n)"), from: bob) }
            #expect(throws: HandOffRefusal.full) { try fixture.submit(.change("b5"), from: bob) }
            #expect(throws: HandOffRefusal.full) { try fixture.handOff.openStream(for: bob, on: work) }
            // Another account isn't affected.
            _ = try fixture.handOff.submit(.change("x"), from: alice, to: home)
            fixture.worker.release()
            for expected in ["1", "2", "3", "4", "5", "6", "b1", "b2", "b3", "b4"] {
                #expect(await fixture.worker.nextStart() == expected)
            }
            _ = try fixture.submit(.change("room again"))
        }
    }

    @Test func refusesWhatItCannotTake() async throws {
        try await Fixture.run { fixture in
            let limits = HandOffLimits()
            #expect(throws: HandOffRefusal.unknownAccount) {
                try fixture.handOff.submit(.read("x"), from: alice, to: AccountID("none"))
            }
            #expect(throws: HandOffRefusal.commandTooLarge) {
                try fixture.submit(FakeCommand(text: "x", byteCount: limits.commandBytes + 1))
            }
            #expect(throws: HandOffRefusal.invalidKey) { try fixture.submit(.read("x"), key: "") }
            let longKey = String(repeating: "k", count: limits.keyBytes + 1)
            #expect(throws: HandOffRefusal.invalidKey) { try fixture.submit(.read("x"), key: longKey) }
        }
    }

    @Test func refusesEverythingUntilItRuns() async throws {
        let fixture = try Fixture()
        #expect(throws: HandOffRefusal.closed) { try fixture.submit(.read("x")) }
        #expect(throws: HandOffRefusal.closed) { try fixture.handOff.openStream(for: alice, on: work) }
        fixture.handOff.shutDown()
        await fixture.handOff.run()
        #expect(throws: HandOffRefusal.closed) { try fixture.submit(.read("x")) }
    }

    @Test func tokenIsCheckedAgainBeforeStarting() async throws {
        try await Fixture.run { fixture in
            let stream = try await fixture.openStream()
            let first = try fixture.submit(.change("first", stalls: true))
            #expect(await fixture.worker.nextStart() == "first")
            let second = try fixture.submit(.change("second"), key: "k")
            fixture.revoked.insert(alice.tokenID)
            fixture.worker.release()
            #expect(await stream.outcome(of: first) == "did first")
            #expect(await stream.outcome(of: second) == "not done: tokenRefused")
            #expect(fixture.worker.started == ["first"])

            let refused = try fixture.handOff.openStream(for: alice, on: work)
            guard case .refused(.tokenRefused) = await refused.next() else {
                Issue.record("expected a refusal")
                return
            }
            #expect(await refused.next() == nil)

            // A new token works, also for the command that wasn't done.
            #expect(try fixture.submit(.change("second"), key: "k", from: Agent(id: alice.id, tokenID: "a2")) == second)
            #expect(await stream.outcome(of: second) == "did second")
        }
    }

    // MARK: Streams

    /// Ends the streams of the revoked token, and no others, even with the queue full.
    @Test func revokingATokenEndsItsStreams() async throws {
        var limits = HandOffLimits()
        (limits.places, limits.placesPerAgent) = (2, 1)
        try await Fixture.run(limits: limits) { fixture in
            let renewed = Agent(id: alice.id, tokenID: "a2")
            let old = [try await fixture.openStream(), try await fixture.openStream()]
            let new = try await fixture.openStream(for: renewed)
            let theirs = try await fixture.openStream(for: bob)
            _ = try fixture.submit(.change("busy", stalls: true), from: bob)
            #expect(await fixture.worker.nextStart() == "busy")
            let waiting = try fixture.submit(.read("waiting"))
            let other = try fixture.submit(.read("other"), from: bob)
            #expect(throws: HandOffRefusal.full) { try fixture.submit(.read("x"), from: Agent(id: AgentID("carol"), tokenID: "c1")) }

            fixture.revoked.insert(alice.tokenID)
            fixture.handOff.recheckStreams()
            for stream in old {
                guard case .refused(.tokenRefused) = await stream.next() else {
                    Issue.record("expected the stream to end")
                    return
                }
                #expect(await stream.next() == nil)
            }
            fixture.worker.release()
            // The agent's other token keeps its stream, which wasn't opened a second time.
            #expect(await new.outcome(of: waiting) == "not done: tokenRefused")
            guard case .finished = await theirs.next() else {
                Issue.record("expected the end of bob's change")
                return
            }
            #expect(await theirs.outcome(of: other) == "did other")
            #expect(fixture.worker.started == ["busy", "other"])
        }
    }

    /// Half of the tokens are revoked while their streams open, so the two checks meet in every
    /// order, and half just after that, so every revocation must be noticed.
    @Test func noStreamOutlivesItsToken() async throws {
        try await Fixture.run { fixture in
            let kept = try await fixture.openStream(for: bob)
            try await withThrowingTaskGroup(of: Void.self) { group in
                for n in 0..<50 {
                    let agent = Agent(id: AgentID("agent \(n)"), tokenID: "\(n)")
                    @Sendable func revoke() {
                        fixture.revoked.insert(agent.tokenID)
                        fixture.handOff.recheckStreams()
                    }
                    group.addTask {
                        var stream: FakeStream?
                        while stream == nil {
                            do throws(HandOffRefusal) { stream = try fixture.handOff.openStream(for: agent, on: work) } catch {
                                guard error == .full else { throw error }
                                await Task.yield()
                            }
                        }
                        if n % 2 == 0 {
                            guard case .opened = await stream?.next() else {
                                Issue.record("the stream didn't open")
                                return
                            }
                            revoke()
                        }
                        // Ends only if the revocation reaches it.
                        while await stream?.next() != nil {}
                    }
                    if n % 2 == 1 {
                        group.addTask {
                            for _ in 0..<n { await Task.yield() }
                            revoke()
                        }
                    }
                }
                try await group.waitForAll()
            }
            let id = try fixture.submit(.read("x"), from: bob)
            #expect(await kept.outcome(of: id) == "did x")
        }
    }

    @Test func slowStreamEndsAndTheWorkerCarriesOn() async throws {
        var limits = HandOffLimits()
        limits.eventsPerStream = 2
        try await Fixture.run(limits: limits) { fixture in
            let (slow, other) = (try await fixture.openStream(), try await fixture.openStream(for: bob))
            var ids: [OperationID] = []
            for n in 1...4 { ids.append(try fixture.submit(.change("\(n)"))) }
            let last = try fixture.submit(.change("last"), from: bob)
            #expect(await other.outcome(of: last) == "did last")
            // It still gets what was in its buffer. The rest can be fetched.
            #expect(await slow.outcome(of: ids[0]) == "did 1")
            #expect(await slow.outcome(of: ids[1]) == "did 2")
            #expect(await slow.next() == nil)
            #expect(ids.map { fixture.result($0) } == ["did 1", "did 2", "did 3", "did 4"])
        }
    }

    @Test func agentHasALimitedNumberOfStreams() async throws {
        var limits = HandOffLimits()
        limits.streamsPerAgent = 2
        try await Fixture.run(limits: limits) { fixture in
            let streams = [try await fixture.openStream(), try await fixture.openStream()]
            let refused = try fixture.handOff.openStream(for: alice, on: work)
            guard case .refused(.tooManyStreams) = await refused.next() else {
                Issue.record("expected a refusal")
                return
            }
            #expect(await refused.next() == nil)
            _ = try await fixture.openStream(for: bob)
            // Every stream of the agent hears of its commands.
            let id = try fixture.submit(.read("x"))
            for stream in streams { #expect(await stream.outcome(of: id) == "did x") }
        }
    }

    @Test func leavingCancelsReadsAndKeepsChanges() async throws {
        var limits = HandOffLimits()
        limits.streamsPerAgent = 2
        try await Fixture.run(limits: limits) { fixture in
            let (first, second) = (try await fixture.openStream(), try await fixture.openStream())
            let theirs = try await fixture.openStream(for: bob)
            let running = try fixture.submit(.read("running", stalls: true), key: "k")
            #expect(await fixture.worker.nextStart() == "running")
            let read = try fixture.submit(.read("read"))
            let change = try fixture.submit(.change("change"))
            let other = try fixture.submit(.read("other"), from: bob)
            // Someone still wants them.
            first.leave()
            #expect(await first.next() == nil)
            let third = try await fixture.openStreamWhenOneHasLeft()
            #expect(fixture.worker.cancelled.isEmpty)

            second.leave()
            third.leave()
            #expect(await theirs.outcome(of: other) == "did other")
            #expect(fixture.worker.started == ["running", "change", "other"])
            #expect(fixture.worker.cancelled == ["running"])
            #expect(fixture.result(running) == "not done: nobodyWaiting")
            #expect(fixture.result(read) == "not done: nobodyWaiting")
            #expect(fixture.result(change) == "did change")

            // The cancelled read can be asked for again with its key.
            let back = try await fixture.openStream()
            fixture.worker.release()
            #expect(try fixture.submit(.read("running", stalls: true), key: "k") == running)
            #expect(await back.outcome(of: running) == "did running")
        }
    }

    @Test func runningChangeSurvivesItsSubscriber() async throws {
        var limits = HandOffLimits()
        limits.streamsPerAgent = 1
        try await Fixture.run(limits: limits) { fixture in
            var stream: FakeStream? = try await fixture.openStream()
            let theirs = try await fixture.openStream(for: bob)
            let change = try fixture.submit(.change("change", stalls: true))
            #expect(await fixture.worker.nextStart() == "change")
            #expect(stream != nil)
            stream = nil  // Dropping it is leaving.
            _ = try await fixture.openStreamWhenOneHasLeft()
            fixture.worker.release()
            let other = try fixture.submit(.read("other"), from: bob)
            #expect(await theirs.outcome(of: other) == "did other")
            #expect(fixture.result(change) == "did change")
        }
    }

    // MARK: Commands with a stream of their own

    @Test func aFollowedReadIsForItsStreamOnly() async throws {
        try await Fixture.run { fixture in
            let general = try await fixture.openStream()
            var own: FakeStream? = try fixture.handOff.follow(.read("own"), from: alice, to: work)
            guard case .finished(let id, let outcome) = await own?.next() else { return #expect(Bool(false)) }
            #expect(text(outcome) == "did own")
            #expect(await own?.next() == nil)
            #expect(fixture.result(id) == nil)
            // Its place is taken as long as the result may be in memory.
            #expect(fixture.places == 1)
            own = nil
            #expect(fixture.places == 0)
            let change = try fixture.handOff.follow(.change("change"), from: alice, to: work)
            guard case .finished(let changed, _) = await change.next() else { return #expect(Bool(false)) }
            // A change is kept and reported too. The first event would be the read, if that were.
            #expect(await general.outcome(of: changed) == "did change")
            #expect(fixture.result(changed) == "did change")
        }
    }

    @Test func leavingStopsOnlyWhatWasFollowed() async throws {
        try await Fixture.run { fixture in
            let general = try await fixture.openStream()
            let running = try fixture.handOff.follow(.read("running", stalls: true), from: alice, to: work)
            #expect(await fixture.worker.nextStart() == "running")
            let waiting = try fixture.handOff.follow(.read("waiting"), from: alice, to: work)
            let kept = try fixture.handOff.follow(.read("kept"), from: alice, to: work)
            let change = try fixture.handOff.follow(.change("change"), from: alice, to: work)
            let read = try fixture.submit(.read("read"))
            // It is behind them in the queue, so they have all arrived when it opens.
            let last = try await fixture.openStream()
            waiting.leave()
            change.leave()
            running.leave()
            guard case .finished(_, let outcome) = await kept.next() else { return #expect(Bool(false)) }
            #expect(text(outcome) == "did kept")
            guard case .finished = await general.next() else { return #expect(Bool(false)) }
            #expect(await general.outcome(of: read) == "did read")
            #expect(fixture.worker.cancelled == ["running"])
            #expect(fixture.worker.started == ["running", "kept", "change", "read"])
            last.leave()
        }
    }

    /// Without this the last general stream would take the agent's MCP calls with it.
    @Test func leavingTheLastStreamKeepsFollowedReads() async throws {
        try await Fixture.run { fixture in
            let general = try await fixture.openStream()
            let own = try fixture.handOff.follow(.read("own", stalls: true), from: alice, to: work)
            #expect(await fixture.worker.nextStart() == "own")
            let read = try fixture.submit(.read("read"))
            // It is behind the read in the queue, so the read has arrived when it opens.
            let last = try await fixture.openStream()
            general.leave()
            last.leave()
            while fixture.result(read) == nil { await Task.yield() }
            #expect(fixture.result(read) == "not done: nobodyWaiting")
            fixture.worker.release()
            guard case .finished(_, let outcome) = await own.next() else { return #expect(Bool(false)) }
            #expect(text(outcome) == "did own")
        }
    }

    @Test func followedCommandsHaveTheSameLimitsAndEndWithTheirToken() async throws {
        var limits = HandOffLimits()
        (limits.places, limits.placesPerAgent) = (4, 2)
        try await Fixture.run(limits: limits) { fixture in
            let streams = [
                try fixture.handOff.follow(.read("running", stalls: true), from: alice, to: work),
                try fixture.handOff.follow(.read("waiting"), from: alice, to: work),
            ]
            #expect(await fixture.worker.nextStart() == "running")
            #expect(throws: HandOffRefusal.agentLimit) { try fixture.handOff.follow(.read("x"), from: alice, to: work) }
            #expect(throws: HandOffRefusal.unknownAccount) { try fixture.handOff.follow(.read("x"), from: bob, to: AccountID("x")) }
            fixture.revoked.insert(alice.tokenID)
            fixture.handOff.recheckStreams()
            for stream in streams {
                switch await stream.next() {
                // The second may be about to start when its token is checked.
                case .refused(.tokenRefused), .finished(_, .notDone(.tokenRefused)): break
                case let other: Issue.record("unexpected: \(String(describing: other))")
                }
                #expect(await stream.next() == nil)
            }
            #expect(fixture.worker.started == ["running"])
        }
    }

    @Test func shutdownAnswersFollowedCommands() async throws {
        let fixture = try Fixture()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { await fixture.handOff.run() }
            while !fixture.isOpen { await Task.yield() }
            let running = try fixture.handOff.follow(.read("running", stalls: true), from: alice, to: work)
            #expect(await fixture.worker.nextStart() == "running")
            let waiting = try fixture.handOff.follow(.change("waiting"), from: alice, to: work)
            fixture.handOff.shutDown()
            for stream in [running, waiting] {
                guard case .finished(_, let outcome) = await stream.next() else { return #expect(Bool(false)) }
                #expect(text(outcome) == "not done: shuttingDown")
            }
            try await group.waitForAll()
        }
        #expect(fixture.places == 0)
    }

    /// A client that lost its stream asks again with its key.
    @Test func aFollowedChangeGoesOnAndItsOutcomeCanBeFound() async throws {
        try await Fixture.run { fixture in
            func follow(_ command: FakeCommand, key: String? = "k", from agent: Agent = alice) throws -> FakeStream {
                try fixture.handOff.follow(command, key: key, from: agent, to: work)
            }
            func outcome(_ stream: FakeStream, of agent: Agent = alice) async -> String? {
                guard case .finished(let id, let outcome) = await stream.next() else { return nil }
                #expect(await stream.next() == nil)
                // The same agent can also fetch it, and nobody else.
                #expect(fixture.result(id, for: agent) == text(outcome))
                #expect(fixture.result(id, for: agent == alice ? bob : alice) == nil)
                return text(outcome)
            }
            let change = FakeCommand.change("change", stalls: true)
            var lost: FakeStream? = try follow(change)
            #expect(await fixture.worker.nextStart() == "change")
            lost?.leave()
            lost = nil
            #expect(fixture.places == 0)
            // While it runs, and also twice.
            let (again, other) = (try follow(change), try follow(change))
            // Behind them in the queue.
            let general = try await fixture.openStream()
            fixture.worker.release()
            #expect(await outcome(again) == "did change")
            #expect(await outcome(other) == "did change")
            // Afterwards, and by REST too.
            #expect(await outcome(try follow(change)) == "did change")
            let id = try fixture.submit(change, key: "k")
            #expect(await general.outcome(of: id) == "did change")
            #expect(await general.outcome(of: id) == "did change")
            #expect(fixture.result(id) == "did change")

            // Another command with the same key isn't carried out.
            guard case .keyReused(id) = await (try follow(.change("different"))).next() else { return #expect(Bool(false)) }
            // The key of another agent is another key, and without one every change is new.
            fixture.worker.release()
            #expect(await outcome(try follow(change, from: bob), of: bob) == "did change")
            #expect(await outcome(try follow(.change("free"), key: nil)) == "did free")
            #expect(await outcome(try follow(.change("free"), key: nil)) == "did free")
            #expect(fixture.worker.started == ["change", "change", "free", "free"])
            #expect(throws: HandOffRefusal.invalidKey) { try follow(change, key: "") }
        }
    }

    /// An uncertain change must not run again. One that wasn't made may.
    @Test func anUncertainChangeIsNotRepeated() async throws {
        try await Fixture.run { fixture in
            for (command, expected, runs) in [
                ("uncertain", "uncertain: who knows", 1), ("not done", "not done: failed(\"no connection\")", 2), ("refuse", "not done: refused(\"not allowed\")", 2),
            ] {
                for _ in 0..<2 {
                    let stream = try fixture.handOff.follow(.change(command), key: command, from: alice, to: work)
                    guard case .finished(let id, let outcome) = await stream.next() else { return #expect(Bool(false)) }
                    #expect(text(outcome) == expected)
                    #expect(fixture.result(id) == expected)
                }
                #expect(fixture.worker.started.count { $0 == command } == runs)
            }
        }
    }

    /// A change that waits keeps its place when its client leaves. Otherwise an agent that keeps leaving could
    /// queue as many as it likes.
    @Test func leavingDoesNotMakeRoomForMoreChanges() async throws {
        var limits = HandOffLimits()
        (limits.places, limits.placesPerAgent) = (8, 3)
        try await Fixture.run(limits: limits) { fixture in
            _ = try fixture.submit(.change("running", stalls: true), from: bob)
            #expect(await fixture.worker.nextStart() == "running")
            for index in 0..<3 { try fixture.handOff.follow(.change("\(index)"), from: alice, to: work).leave() }
            #expect(fixture.places == 3)
            #expect(throws: HandOffRefusal.agentLimit) { try fixture.handOff.follow(.change("more"), from: alice, to: work) }
            // A read is stopped, so it does make room.
            try fixture.handOff.follow(.read("read"), from: bob, to: work).leave()
            // A read that nobody has seen leave yet may still start.
            while fixture.places > 3 { await Task.yield() }
            fixture.worker.release()
            for index in 0..<3 { #expect(await fixture.worker.nextStart() == "\(index)") }
            while fixture.places > 1 { await Task.yield() }
            let stream = try fixture.handOff.follow(.change("last"), from: alice, to: work)
            guard case .finished = await stream.next() else { return #expect(Bool(false)) }
            #expect(!fixture.worker.started.contains("read"))
        }
    }

    // MARK: Shutdown

    /// The stream of a change that is running ends without an event, because nobody knows yet.
    @Test func shutdownFinishesAFollowedChange() async throws {
        let fixture = try Fixture()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { await fixture.handOff.run() }
            while !fixture.isOpen { await Task.yield() }
            let stream = try fixture.handOff.follow(.change("running", stalls: true), key: "k", from: alice, to: work)
            #expect(await fixture.worker.nextStart() == "running")
            fixture.handOff.shutDown()
            #expect(await stream.next() == nil)
            fixture.worker.release()
            try await group.waitForAll()
            #expect(fixture.worker.cancelled.isEmpty && fixture.worker.started == ["running"])
        }
        #expect(fixture.places == 0)
    }

    @Test func shutdownReportsWhatHasNotStarted() async throws {
        let fixture = try Fixture()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { await fixture.handOff.run() }
            while !fixture.isOpen { await Task.yield() }
            let stream = try await fixture.openStream()
            let running = try fixture.submit(.change("running", stalls: true))
            #expect(await fixture.worker.nextStart() == "running")
            let change = try fixture.submit(.change("change"))
            let read = try fixture.submit(.read("read"))
            fixture.handOff.shutDown()
            #expect(throws: HandOffRefusal.closed) { try fixture.submit(.change("late")) }

            // The stream ends while the running change goes on.
            #expect(await stream.outcome(of: read) == "not done: shuttingDown")
            #expect(await stream.outcome(of: change) == "not done: shuttingDown")
            #expect(await stream.next() == nil)
            #expect(fixture.result(running) == nil)
            fixture.worker.release()
            try await group.waitForAll()
            #expect(fixture.result(running) == "did running")
            #expect(fixture.worker.started == ["running"])
            #expect(fixture.places == 0)
        }
    }

    @Test func shutdownCancelsARunningRead() async throws {
        let fixture = try Fixture()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { await fixture.handOff.run() }
            while !fixture.isOpen { await Task.yield() }
            let stream = try await fixture.openStream()
            let read = try fixture.submit(.read("read", stalls: true))
            #expect(await fixture.worker.nextStart() == "read")
            fixture.handOff.shutDown()
            #expect(await stream.outcome(of: read) == "not done: shuttingDown")
            try await group.waitForAll()
            #expect(fixture.worker.cancelled == ["read"])
        }
    }

    @Test func cancellationAlsoLeavesNothingBehind() async throws {
        let fixture = try Fixture()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { await fixture.handOff.run() }
            while !fixture.isOpen { await Task.yield() }
            let running = try fixture.submit(.change("running", stalls: true))
            #expect(await fixture.worker.nextStart() == "running")
            let waiting = try fixture.submit(.change("waiting"))
            group.cancelAll()
            try await group.waitForAll()
            #expect(fixture.result(running) == "failed: cancelled")
            #expect(fixture.result(waiting) == "not done: shuttingDown")
            #expect(fixture.places == 0)
            #expect(throws: HandOffRefusal.closed) { try fixture.submit(.change("late")) }
        }
    }

    // MARK: Concurrency

    /// Accepted commands submitted while others shut the system down are either done or reported.
    @Test func manySubmittersLoseNothingAtShutdown() async throws {
        for _ in 0..<20 {
            var limits = HandOffLimits()
            limits.resultsPerAgent = 1000
            let fixture = try Fixture(limits: limits)
            let accepted = Mutex<[(id: OperationID, agent: Agent, name: String)]>([])
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await fixture.handOff.run() }
                while !fixture.isOpen { await Task.yield() }
                for n in 0..<8 {
                    group.addTask {
                        let agent = Agent(id: AgentID("agent \(n)"), tokenID: "")
                        for i in 0..<1000 {
                            let name = "\(n).\(i)"
                            do throws(HandOffRefusal) {
                                let id = try fixture.handOff.submit(.change(name), from: agent, to: work)
                                accepted.withLock { $0.append((id, agent, name)) }
                            } catch {
                                if error == .closed { return }
                                await Task.yield()
                            }
                        }
                    }
                }
                while fixture.worker.started.count < 50 { await Task.yield() }
                fixture.handOff.shutDown()
            }
            let started = Set(fixture.worker.started)
            for (id, agent, name) in accepted.withLock({ $0 }) {
                #expect(fixture.result(id, for: agent) == (started.contains(name) ? "did \(name)" : "not done: shuttingDown"))
            }
            #expect(started.count == fixture.worker.started.count)
            #expect(fixture.places == 0)
        }
    }

    @Test func manySubmittersRunEveryCommandOnce() async throws {
        var limits = HandOffLimits()
        limits.resultsPerAgent = 1000
        try await Fixture.run(limits: limits) { fixture in
            // Two tasks for each agent submit the same commands with the same keys.
            let ids = try await withThrowingTaskGroup(of: [OperationID].self) { group in
                for task in 0..<32 {
                    group.addTask {
                        let agent = Agent(id: AgentID("agent \(task / 2)"), tokenID: "")
                        var ids: [OperationID] = []
                        while ids.count < 50 {
                            let command = FakeCommand.change("\(task / 2).\(ids.count)")
                            do throws(HandOffRefusal) {
                                ids.append(try fixture.handOff.submit(command, key: command.text, from: agent, to: work))
                            } catch {
                                guard error == .full || error == .agentLimit else { throw error }
                                await Task.yield()
                            }
                        }
                        return ids
                    }
                }
                return try await group.reduce(into: Set()) { $0.formUnion($1) }
            }
            #expect(ids.count == 16 * 50)
            while fixture.places > 0 || fixture.worker.started.count < ids.count { await Task.yield() }
            let expected = Set((0..<16).flatMap { agent in (0..<50).map { "\(agent).\($0)" } })
            #expect(fixture.worker.started.count == expected.count)
            #expect(Set(fixture.worker.started) == expected)
        }
    }
}

extension Fixture {
    var isOpen: Bool { handOff.accounts.values.allSatisfy { $0.store.isOpen } }

    /// Opens a stream for an agent that had as many as it may. So it proves that the mail system has
    /// seen one of them leave.
    func openStreamWhenOneHasLeft() async throws -> FakeStream {
        while true {
            let stream = try handOff.openStream(for: alice, on: work)
            if case .opened = await stream.next() { return stream }
            await Task.yield()
        }
    }
}
