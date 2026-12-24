import Foundation
@testable import Outbox
import Policy
import Testing

/// How much to test. The variables are for the longer run and for repeating a failure.
private enum Run {
    private static func number(_ name: String) -> UInt64? { ProcessInfo.processInfo.environment[name].flatMap { UInt64($0) } }

    static let normalRounds = 60
    static let rounds = Int(number("LEDGER_ROUNDS") ?? UInt64(normalRounds))
    static let seed = number("LEDGER_SEED") ?? 38
    /// Runs only this round.
    static let only = number("LEDGER_ROUND").map { Int($0) }
    static let timeLimit = rounds <= normalRounds ? 2 : 24 * 60
    static let operations = 150

    static var list: [Int] { only.map { [$0] } ?? Array(0..<rounds) }
    static func generator(_ kind: UInt64, _ round: Int) -> SeededGenerator {
        SeededGenerator(state: (seed ^ kind &* 0x100_0000_01B3) &+ UInt64(round) &* 0xD6E8_FEB8_6659_FD93)
    }
}

/// Compares the ledger with what really happened, in real time. The model knows nothing of the ledger's
/// own time: it has a list of messages that went out, and adds up every window.
private struct World {
    struct Agent {
        var name: String
        var account: String
        var limits: Limits
    }

    struct Sent {
        var agent: String
        var account: String
        var count: Int
        var time: Int64
    }

    struct Open {
        var id: Int64
        var agent: Agent
        var count: Int
        var number: Int
    }

    /// For rounds in which nothing goes wrong, so the exact answer is known.
    struct Exact {
        var id: Int64
        var agent: Agent
        var count: Int
        var end: Int64?
    }

    let folder: TestFolder
    let disk: TestDisk
    let clock = TestClock()
    /// Whether calls fail and the machine is started again.
    let isRough: Bool
    var random: SeededGenerator
    var program: Program
    var agents: [Agent] = []
    var open: [Open] = []
    var sent: [Sent] = []
    var exact: [Exact] = []
    var hits: [Int64] = []
    /// The switch as the model knows it. `nil` if a failure left it uncertain.
    var isStopped: Bool? = false
    /// `stop` was called in this run of the program.
    var isStopRequested = false
    /// `resume` failed, so its record may be in the file or not.
    var hasResumeFailed = false
    /// Messages that must never get a second permit: sent, or perhaps sent.
    var finished: [(number: Int, time: Int64)] = []
    /// It is certain that nobody got them.
    var unsent: [Int] = []
    var secret: LedgerSecret?
    var repetitions = 0
    var nextNumber = 0
    var grants = 0, refusals = 0, problems: [String] = []

    init(isRough: Bool, random: SeededGenerator) throws {
        self.isRough = isRough
        self.random = random
        folder = try TestFolder()
        disk = TestDisk(folder)
        program = Program(folder, disk, clock)
        try program.file.create()
        // Close to the ceiling in some rounds, so that it is tested too.
        let isLarge = Bool.random(using: &self.random)
        for index in 0..<Int.random(in: 1...4, using: &self.random) {
            func number(_ small: ClosedRange<Int>, _ large: ClosedRange<Int>) -> Int { Int.random(in: isLarge ? large : small, using: &self.random) }
            agents.append(Agent(
                name: "agent\(index)", account: "account\(index % 2)",
                limits: Limits(message: number(1...12, 50...200), hour: number(5...30, 100...500), day: number(10...60, 200...500), account: 0)))
        }
        // One limit for each account.
        for account in ["account0", "account1"] {
            let limit = isLarge ? Int.random(in: 250...500, using: &self.random) : Int.random(in: 20...100, using: &self.random)
            for index in agents.indices where agents[index].account == account { agents[index].limits.account = limit }
        }
    }

    mutating func expect(_ holds: Bool, _ problem: @autoclosure () -> String) {
        if !holds, problems.count < 5 { problems.append("at \(clock.real): \(problem())") }
    }

    mutating func chance(_ percent: Int) -> Bool { Int.random(in: 0..<100, using: &random) < percent }

    // MARK: Checks

    /// The message goes out now. Every window that ends now must be within its limits.
    mutating func send(_ message: Open) {
        let now = clock.real
        expect(isStopped != true && !isStopRequested, "sent although stopped")
        sent.append(Sent(agent: message.agent.name, account: message.agent.account, count: message.count, time: now))
        func sum(_ window: Int64, _ matches: (Sent) -> Bool = { _ in true }) -> Int {
            sent.reduce(0) { $0 + (now - $1.time < window && matches($1) ? $1.count : 0) }
        }
        let agent = message.agent
        let sums = [
            ("message", message.count, agent.limits.message),
            ("agent and hour", sum(hour) { $0.agent == agent.name }, agent.limits.hour),
            ("agent and day", sum(day) { $0.agent == agent.name }, agent.limits.day),
            ("account and day", sum(day) { $0.account == agent.account }, agent.limits.account),
            ("service and day", sum(day), 500),
        ]
        for (name, number, limit) in sums { expect(number <= limit, "\(number) for \(name), limit \(limit)") }
    }

    /// The right answer in a calm round: `nil` for a permit.
    mutating func expected(_ agent: Agent, _ count: Int) -> SendRefusal? {
        let now = clock.real
        if isStopped == true { return .stopped }
        var limit: SendRefusal.Limit?
        func sum(_ window: Int64, _ matches: (Exact) -> Bool = { _ in true }) -> Int {
            exact.reduce(count) { sum, entry in
                let counts = entry.end.map { now - $0 <= window } ?? true
                return sum + (counts && matches(entry) ? entry.count : 0)
            }
        }
        if count > agent.limits.message {
            limit = .message
        } else if sum(day) > 500 {
            limit = .serviceDay
        } else if sum(day, { $0.agent.account == agent.account }) > agent.limits.account {
            limit = .accountDay
        } else if sum(day, { $0.agent.name == agent.name }) > agent.limits.day {
            limit = .agentDay
        } else if sum(hour, { $0.agent.name == agent.name }) > agent.limits.hour {
            limit = .agentHour
        }
        guard let limit else { return nil }
        hits = hits.filter { now - $0 <= hour } + [now]
        if hits.count >= 10 { isStopped = true }
        return .overLimit(limit)
    }

    // MARK: Operations

    mutating func step() throws {
        switch Int.random(in: 0..<100, using: &random) {
        case 0..<40: try request()
        case 40..<65: finish()
        case 65..<80: passTime()
        case 80..<84: clock.setWall(error: Int64.random(in: -400 * 86400...400 * 86400, using: &random))
        case 84..<86: stop()
        case 86..<91: resume()
        case 91..<95: try restart(isCrash: Bool.random(using: &random))
        case 95..<97:
            // The permit goes out of use, perhaps in the middle of sending.
            guard let index = open.indices.randomElement(using: &random) else { return }
            let message = open.remove(at: index)
            if chance(50), program.allowsSending { send(message) }
            program.file.note([message.id: .unknown])
            // Written down with the next call, which is now.
            check(program.prepare())
            ended(message, .unknown)
        default:
            guard isRough else { return }
            switch Int.random(in: 0..<4, using: &random) {
            case 0: disk.set { $0.room = Int.random(in: 0..<600, using: &random) }
            case 1: disk.set { $0.room = nil }
            default: plan()
            }
        }
        if disk.isDead { try restart(isCrash: true) }
    }

    mutating func plan() {
        let fault: TestDisk.Fault = switch Int.random(in: 0..<5, using: &random) {
        case 0: .fail
        case 1: .failAfter
        default: .crash(after: Int.random(in: 0..<400, using: &random))
        }
        disk.plan(fault, inCalls: Int.random(in: 1...8, using: &random))
    }

    mutating func check(_ error: LedgerError?) {
        if !isRough { expect(error == nil, "failed with \(error!)") }
    }

    mutating func passTime() {
        let longest: Int64 = [1000, hour / 6, hour + 1, day / 3, day + 1].randomElement(using: &random)!
        clock.advance(Int64.random(in: 0...longest, using: &random))
        // The edge of a window is where mistakes are.
        if chance(20), let last = sent.randomElement(using: &random) {
            let edge = last.time + (Bool.random(using: &random) ? hour : day) + Int64.random(in: -1...1, using: &random)
            if edge > clock.real { clock.advance(edge - clock.real) }
        }
    }

    mutating func request() throws {
        let agent = agents.randomElement(using: &random)!
        if chance(5), let old = finished.randomElement(using: &random) {
            // The same message again. It is remembered for 7 days of the ledger's time, which is never faster.
            guard clock.real - old.time <= 7 * day else { return }
            // The same bytes, the same command with other bytes, or its key with another message.
            let kind = Int.random(in: 0..<3, using: &random)
            let operation = kind == 0 ? makeOperation() : makeOperation(old.number, content: kind == 1 ? old.number : -1)
            let result = program.request(try makeRequest(
                kind == 0 ? old.number : -1_000_000 - nextNumber, count: 1, agent: agent.name, account: agent.account, limits: agent.limits,
                operation: operation))
            switch (kind, result) {
            case (_, .success): expect(false, "message \(old.number) got a second permit, kind \(kind)")
            case (_, .failure(.overLimit)): expect(false, "a limit hit for a message known already")
            case (1, .failure(.repeated(let outcome, _))): expect(outcome != .notSent, "\(old.number) isn't known as sent")
            case (2, .failure(.keyReused)), (0, .failure(.alreadyTried)), (0, .failure(.stopped)), (_, .failure(.ledger)): break
            case (_, .failure(let refusal)): expect(false, "\(refusal) for a repeated message, kind \(kind)")
            }
            repetitions += 1
            return
        }
        if !isRough, chance(5), let number = unsent.randomElement(using: &random) {
            // Its command may be tried again, with the same message only.
            let answer = try program.request(makeRequest(
                -1_000_000 - nextNumber, count: 600, agent: agent.name, account: agent.account, limits: agent.limits,
                operation: makeOperation(number, content: number)))
            let expected = expected(agent, 600)
            expect(answer == .failure(expected!), "\(answer) for a message that wasn't sent, instead of \(expected!)")
            return
        }
        let count = Int.random(in: 1...(chance(5) ? 600 : agent.limits.message), using: &random)
        nextNumber += 1
        let request = try makeRequest(
            nextNumber, count: count, agent: agent.name, account: agent.account, limits: agent.limits,
            operation: makeOperation(nextNumber, content: nextNumber))
        let answer = isRough ? nil : expected(agent, count)
        switch program.request(request) {
        case .success(let id):
            grants += 1
            expect(isStopped != true && !isStopRequested, "a permit although stopped")
            if !isRough { expect(answer == nil, "a permit instead of \(answer!)") }
            open.append(Open(id: id, agent: agent, count: count, number: nextNumber))
            exact.append(Exact(id: id, agent: agent, count: count, end: nil))
        case .failure(let refusal):
            refusals += 1
            if !isRough { expect(answer == refusal, "\(refusal) instead of \(String(describing: answer))") }
            // It may be the hit that stops everything.
            if isRough, case .stopped = refusal {} else if isRough, isStopped == false { isStopped = nil }
        }
    }

    /// Sends the message, or doesn't, and says how it ended.
    mutating func finish() {
        guard let index = open.indices.randomElement(using: &random) else { return }
        let message = open.remove(at: index)
        let outcome: SendOutcome
        if program.allowsSending, chance(80) {
            send(message)
            outcome = chance(80) ? .sent : .unknown
            if chance(30) { clock.advance(Int64.random(in: 0...60_000, using: &random)) }
        } else {
            outcome = .notSent
        }
        check(program.end(message.id, outcome))
        ended(message, outcome)
    }

    mutating func ended(_ message: Open, _ outcome: SendOutcome) {
        if outcome == .notSent { unsent.append(message.number) } else { finished.append((message.number, clock.real)) }
        if let index = exact.firstIndex(where: { $0.id == message.id }) { exact[index].end = clock.real }
    }

    mutating func stop() {
        isStopRequested = true
        let error = program.stop()
        check(error)
        isStopped = error == nil ? true : isStopped == true ? true : nil
        expect(!program.allowsSending, "stopping has no effect")
    }

    mutating func resume() {
        // As `SendLedger` does it: what was asked for before is written first.
        let error = program.resume()
        check(error)
        if error == nil {
            // Hits are forgotten only if it was on.
            if isStopped != false { hits = [] }
            (isStopped, isStopRequested) = (false, false)
            hasResumeFailed = false
        } else {
            // It stays on, but only this run of the program knows that for certain.
            hasResumeFailed = true
        }
    }

    mutating func restart(isCrash: Bool) throws {
        if !isCrash { program.file.close() }
        // The old one is gone before the new one starts.
        program = Program(folder, disk, clock)
        if isRough {
            // Otherwise the last write may be there or not.
            if !disk.isDead, chance(70) { disk.reset() }
            if chance(50) {
                try disk.losePower(using: &random)
                clock.reboot(origin: Int64.random(in: 0...3 * day, using: &random))
            }
            disk.set { $0.isDead = false }
        } else {
            clock.advance(Int64.random(in: 0...hour, using: &random))
        }
        isStopRequested = false
        if hasResumeFailed, isStopped == true { isStopped = nil }
        hasResumeFailed = false
        // Whether they were sent is known only here. The ledger must take them for sent.
        for message in open {
            finished.append((message.number, clock.real))
            if let index = exact.firstIndex(where: { $0.id == message.id }) { exact[index].end = clock.real }
        }
        open = []
        recall()
        check(program.prepare())
        if disk.isDead { try restart(isCrash: true) }
    }

    /// The new run knows every message that was sent or may have been, before it accepts any command.
    mutating func recall() {
        switch program.recall() {
        case .success(let memory):
            expect(secret == nil || secret == memory.secret, "another secret")
            secret = memory.secret
            let known = Set(memory.sends.map(\.operation.id))
            for (number, time) in finished where clock.real - time <= 7 * day {
                expect(known.contains(makeOperation(number).id), "message \(number) is forgotten")
            }
            for number in unsent where !isRough { expect(!known.contains(makeOperation(number).id), "\(number) wasn't sent") }
        case .failure(let error): check(error)
        }
    }

    /// Nothing that happened may lock sending for good.
    mutating func recover() throws {
        disk.reset()
        try restart(isCrash: true)
        disk.reset()
        let error = program.prepare()
        expect(error == nil, "the ledger can't be used any more: \(error!)")
        clock.advance(day + 1)
        expect(program.resume() == nil, "sending can't be turned on again")
        let agent = agents[0]
        for number in 1...2 {
            let request = try makeRequest(-number, count: 1, agent: agent.name, account: agent.account, limits: agent.limits)
            guard case .success(let id) = program.request(request) else {
                expect(false, "no permit after a day")
                return
            }
            expect(program.end(id, .sent) == nil, "a permit can't be ended")
            clock.advance(day + 1)
        }
    }
}

@Suite(.timeLimit(.minutes(Run.timeLimit))) struct LedgerModelTests {
    /// Crashes, power cuts, failed calls, a full disk, restarts and clock jumps.
    @Test func noWindowOfRealTimeIsEverOverALimit() throws {
        var (grants, refusals, repetitions) = (0, 0, 0)
        for round in Run.list {
            var world = try World(isRough: true, random: Run.generator(1, round))
            for _ in 0..<Run.operations where world.problems.isEmpty { try world.step() }
            if world.problems.isEmpty { try world.recover() }
            #expect(world.problems.isEmpty, "LEDGER_SEED=\(Run.seed) LEDGER_ROUND=\(round)")
            grants += world.grants
            refusals += world.refusals
            repetitions += world.repetitions
        }
        // Otherwise the test shows nothing. One round alone may have few.
        guard Run.only == nil else { return }
        #expect(grants > 5 * Run.list.count)
        #expect(refusals > 5 * Run.list.count)
        #expect(repetitions > Run.list.count / 2)
    }

    /// Without failures, each answer is exactly the right one: not too strict either. The program is still
    /// restarted and crashes, and the wall clock still jumps.
    @Test func everyAnswerIsExactWhenNothingFails() throws {
        for round in Run.list {
            var world = try World(isRough: false, random: Run.generator(2, round))
            for _ in 0..<Run.operations where world.problems.isEmpty { try world.step() }
            #expect(world.problems.isEmpty, "LEDGER_SEED=\(Run.seed) LEDGER_ROUND=\(round)")
        }
    }
}
