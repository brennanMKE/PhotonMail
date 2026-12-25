import Foundation
import HTTPCore
import MailCore
@testable import Outbox
import Policy
import Testing

/// How much to test. The variables are for a longer run and for repeating a failure.
private enum Run {
    private static func number(_ name: String) -> UInt64? { ProcessInfo.processInfo.environment[name].flatMap { UInt64($0) } }

    static let normalRounds = 60
    static let rounds = Int(number("OUTBOX_ROUNDS") ?? UInt64(normalRounds))
    static let seed = number("OUTBOX_SEED") ?? 42
    /// Runs only this round.
    static let only = number("OUTBOX_ROUND").map { Int($0) }
    static let timeLimit = rounds <= normalRounds ? 2 : 60
    static let operations = 120

    static var list: [Int] { only.map { [$0] } ?? Array(0..<rounds) }
    static func generator(_ round: Int) -> SeededGenerator { SeededGenerator(state: seed &* 0x100_0000_01B3 &+ UInt64(round) &* 0xD6E8_FEB8_6659_FD93) }
}

/// Does things in random order and has its own list of what may go out. It asks the outbox nothing about
/// that: when a message reaches the server, the list and the ledger's file must both say that it may.
private final class OutboxModel {
    struct Message {
        /// Counts up, because IDs differ in each run of the test.
        let number: Int
        let submission: Submission
        let reports: Reports
        let agent: String
        let digest: MessageDigest
        /// The role needed no approval when it was submitted.
        let isExempt: Bool
        let submitted: Int64
        var approved: Int64?
        var isGone = false
    }

    enum Kind: CaseIterable { case approval, exempt, narrow, none }

    static let agents = ["a", "b"]
    static let people = ["bob@example.com", "cat@example.com", "dan@example.com"]

    let world: OutboxWorld
    var random: SeededGenerator
    var kinds: [String: Kind] = [:]
    var messages: [OutboxID: Message] = [:]
    var messageCount = 0
    /// Everything ever submitted, also in earlier runs of the program.
    var submissions: [Submission] = []
    /// Proofs that the owner gave at some time, for messages of any run.
    var proofs: [(id: OutboxID, digest: MessageDigest)] = []
    var wire: [(digest: MessageDigest, operation: SubmittedOperation, agent: String, count: Int, time: Int64)] = []
    /// By the owner, in this run or known to be on the disk.
    var isStopped = false
    var hasCrashed = false
    var problems: [String] = []
    /// How often something interesting happened, so that the test is known to test something.
    var seen: [String: Int] = [:]

    init(_ random: SeededGenerator) throws {
        self.random = random
        world = try OutboxWorld()
        for agent in Self.agents { try setRole(agent, agent == "a" ? .approval : .exempt) }
    }

    func chance(_ percent: Int) -> Bool { Int.random(in: 0..<100, using: &random) < percent }
    func expect(_ holds: Bool, _ problem: @autoclosure () -> String) { if !holds, problems.count < 5 { problems.append(problem()) } }
    func randomMessage() -> OutboxID? { messages.sorted { $0.value.number < $1.value.number }.randomElement(using: &random)?.key }
    func note(_ event: String) { seen[event, default: 0] += 1 }

    func allowed(_ agent: String) -> Set<String> {
        switch kinds[agent]! {
        case .approval: Set(Self.people)
        case .exempt: Set(Self.people.prefix(2))
        case .narrow: [Self.people[2]]
        case .none: []
        }
    }

    func setRole(_ agent: String, _ kind: Kind) throws {
        kinds[agent] = kind
        world.authorities[agent] = switch kind {
        case .approval: try makeAuthority(try makeRole(limits: Limits(message: 3)))
        case .exempt: try makeAuthority(try makeRole(.never, to: Array(Self.people.prefix(2)), limits: Limits(message: 3)))
        case .narrow: try makeAuthority(try makeRole(to: [Self.people[2]], limits: Limits(message: 3)))
        case .none: nil
        }
    }

    // MARK: The check

    /// The final dot of this message went out just now.
    func reachedServer(_ id: OutboxID, _ message: Message, approvalAtStart: Int64?, started: Int64) throws {
        let now = world.clock.real, name = "message \(message.digest.words[0])"
        note("sent")
        let recipients = (message.submission.message.to + message.submission.message.cc + message.submission.message.bcc).map(\.address.description)
        expect(!hasCrashed, "\(name) sent after the crash")
        expect(!isStopped, "\(name) sent although stopped")
        expect(!message.isGone, "\(name) sent after it was taken back")
        expect(Set(recipients).isSubset(of: allowed(message.agent)), "\(name) sent to somebody not allowed")
        if let approved = approvalAtStart {
            note("sent with approval")
            expect(started - approved < 15 * 60_000, "\(name) sent with an old approval")
        } else {
            note("sent without approval")
            expect(message.isExempt && kinds[message.agent] == .exempt, "\(name) sent without approval")
            expect(started - message.submitted < 15 * 60_000, "\(name) sent too late")
        }
        expect(!wire.contains { $0.digest == message.digest }, "\(name) sent twice")
        // The same command, perhaps with another date or another message.
        let operation = message.submission.operation
        expect(!wire.contains { $0.operation.id == operation.id }, "the command of \(name) sent twice")
        wire.append((message.digest, operation, message.agent, recipients.count, now))
        // The disk says it before the message goes out: an open permit for exactly this message.
        let (state, _) = try LedgerFile.read(try world.folder.bytes())
        expect(state.entries.contains { $0.permit.digest == message.digest && $0.outcome == nil && $0.permit.count == recipients.count }, "\(name) sent without a permit")
        let hourly = wire.reduce(0) { $0 + ($1.agent == message.agent && now - $1.time < hour ? $1.count : 0) }
        expect(hourly <= 20, "\(hourly) recipients in an hour")
    }

    /// Each message that has left the outbox has one ending, and no other has any.
    func checkReports(_ outbox: MessageOutbox) {
        let present = Set(outbox.items().map(\.id))
        for (id, message) in messages {
            let endings = message.reports.list.count { if case .ended = $0 { true } else { false } }
            if present.contains(id) { expect(endings == 0, "\(endings) endings of a message that waits") }
            else { expect(endings <= 1, "\(endings) endings") }
            if endings == 1 { note("ending") }
        }
    }

    // MARK: Operations

    func step(_ outbox: MessageOutbox, _ ledger: SendLedger) async throws {
        switch Int.random(in: 0..<100, using: &random) {
        case 0..<25: await submit(outbox)
        case 25..<45: await approve(outbox)
        case 45..<75: try await send(outbox, ledger)
        default: try await change(outbox, ledger)
        }
    }

    /// Also happens in the middle of sending.
    func change(_ outbox: MessageOutbox, _ ledger: SendLedger) async throws {
        switch Int.random(in: 0..<100, using: &random) {
        case 0..<15:
            guard let id = randomMessage() else { return }
            note("taken back")
            if chance(50) { _ = try? await outbox.reject(id, by: nil) } else { _ = try? await outbox.cancel(id, by: messages[id]!.submission.submitter.agent) }
            messages[id]?.isGone = true
        case 15..<40: world.clock.advance(Int64.random(in: 0...[60_000, 16 * 60_000, hour, day].randomElement(using: &random)!, using: &random))
        case 40..<65: try setRole(Self.agents.randomElement(using: &random)!, Kind.allCases.randomElement(using: &random)!)
        case 65..<70:
            isStopped = true
            note("stopped")
            try? await ledger.stop()
        case 70..<95:
            // Back to work.
            if !world.disk.isDead {
                try await ledger.resume()
                isStopped = false
            }
            for agent in Self.agents where chance(50) { try setRole(agent, agent == "a" ? .approval : .exempt) }
        default: crash()
        }
    }

    func crash() {
        world.disk.set { $0.isDead = true }
        hasCrashed = true
        note("crash")
    }

    func submit(_ outbox: MessageOutbox) async {
        let agent = Self.agents.randomElement(using: &random)!
        let submission: Submission
        if chance(25), let old = submissions.randomElement(using: &random) {
            // Repeated as it was, as after a restart, when the date is another, or with its key for something else.
            let message = old.message
            let operation = old.operation
            func again(_ operation: SubmittedOperation, _ stamp: Int) -> Submission {
                makeSubmission(
                    stamp, to: message.to.map(\.address.description), bcc: message.bcc.map(\.address.description),
                    from: old.submitter.agent.text, operation: operation)
            }
            submissions.append(old)
            submission = switch Int.random(in: 0..<3, using: &random) {
            case 0: old
            case 1: again(operation, 1_000_000 + submissions.count)
            default: again(SubmittedOperation(id: operation.id, content: digest(-1).words, submitted: 0), 1_000_000 + submissions.count)
            }
            if wire.contains(where: { $0.operation.id == operation.id }) { note("repeated") }
        } else {
            let people = Self.people.shuffled(using: &random).prefix(Int.random(in: 1...3, using: &random))
            let (to, bcc) = (Array(people.prefix(1)), Array(people.dropFirst()))
            submission = makeSubmission(submissions.count, to: to, bcc: bcc, from: agent, operation: makeOperation(submissions.count))
            submissions.append(submission)
        }
        let owner = submission.submitter.agent.text
        let reports = Reports()
        let reported = Submission(
            submitter: submission.submitter, message: submission.message, composition: submission.composition, stamp: submission.stamp,
            operation: submission.operation, report: reports.add)
        guard let (id, status) = try? await outbox.submit(reported), let item = outbox.items().first(where: { $0.id == id }) else { return }
        expect((status == .ready) == (kinds[owner] == .exempt), "wrong status")
        messageCount += 1
        messages[id] = Message(
            number: messageCount, submission: submission, reports: reports, agent: owner, digest: item.digest, isExempt: kinds[owner] == .exempt, submitted: world.clock.real)
        if chance(80) { proofs.append((id, item.digest)) }
    }

    func approve(_ outbox: MessageOutbox) async {
        // Mostly the right one, sometimes one from before, one for other bytes, or one used already.
        guard var proof = proofs.randomElement(using: &random) else { return }
        if chance(60), let last = proofs.last { proof = last }
        if chance(15), let other = proofs.randomElement(using: &random) { proof.digest = other.digest }
        let isRight = messages[proof.id]?.digest == proof.digest
        let isNew = messages[proof.id]?.approved == nil
        if (try? await outbox.approve(OwnerProof(id: proof.id, digest: proof.digest))) != nil {
            expect(isRight && isNew, "a wrong or used approval was taken")
            note("approved")
            messages[proof.id]?.approved = world.clock.real
        }
    }

    func send(_ outbox: MessageOutbox, _ ledger: SendLedger) async throws {
        guard let id = randomMessage(), let message = messages[id] else { return }
        let started = world.clock.real
        let sender = FakeSender(world.wire, [.sent, .sent, .sent, .unknown, .notSent(.serverUnavailable)].randomElement(using: &random)!)
        let before = world.wire.sent.count
        sender.beforeDot = {
            if self.chance(40) { try? await self.change(outbox, ledger) }
        }
        sender.hasCrashed = { self.hasCrashed }
        sender.afterDot = {
            do { try self.reachedServer(id, self.messages[id]!, approvalAtStart: message.approved, started: started) } catch { self.expect(false, "\(error)") }
            if self.chance(15) { self.crash() }
        }
        let report = try? await outbox.send(id, through: sender)
        if case .notSent(.heldBack)? = report?.delivery { note("held back") }
        expect(world.wire.sent.count <= before + 1, "two at once")
        if let report {
            let ending = messages[id]?.reports.list.last
            switch report.delivery {
            case .sent: expect(ending == .ended(.sent), "sent, but reported as \(String(describing: ending))")
            case .unknown: expect(ending == .ended(.unknown), "unknown, but reported as \(String(describing: ending))")
            case .notSent: expect(ending != .ended(.sent) && ending != .ended(.unknown), "not sent, but reported as \(String(describing: ending))")
            }
        }
        checkReports(outbox)
        if report != nil { messages[id] = nil }
    }

    // MARK: Rounds

    func play() async throws {
        var left = Run.operations
        while left > 0, problems.isEmpty {
            left = try await world.run { outbox, ledger in
                var left = left
                // Nothing is left from before.
                expect(outbox.items().isEmpty, "messages after a restart")
                while left > 0, problems.isEmpty, !hasCrashed {
                    left -= 1
                    try await step(outbox, ledger)
                }
                return left
            }
            // A stop that the crash kept off the disk may be lost. The owner sees that.
            world.disk.reset()
            if hasCrashed {
                let (state, _) = try LedgerFile.read(try world.folder.bytes())
                isStopped = state.stop != nil
                messages = [:]
                hasCrashed = false
            }
        }
    }
}

@Suite(.timeLimit(.minutes(Run.timeLimit))) struct OutboxModelTests {
    @Test func nothingGoesOutThatMayNot() async throws {
        var seen: [String: Int] = [:]
        for round in Run.list {
            let model = try OutboxModel(Run.generator(round))
            try await model.play()
            #expect(model.problems.isEmpty, "OUTBOX_SEED=\(Run.seed) OUTBOX_ROUND=\(round): \(model.problems)")
            seen.merge(model.seen, uniquingKeysWith: +)
        }
        // Otherwise the test shows nothing. One round alone may have few.
        guard Run.only == nil else { return }
        for event in ["sent with approval", "sent without approval", "approved", "taken back", "stopped", "crash", "held back", "ending", "repeated"] {
            #expect(seen[event, default: 0] > Run.rounds / 4, "\(event): \(seen)")
        }
    }
}
