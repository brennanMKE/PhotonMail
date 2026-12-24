import MailCore
import Policy

/// What the ledger's records add up to, and the decisions made from it. No I/O.
///
/// Its time only moves forward, and never faster than real time (docs/SEND-LEDGER.md).
struct LedgerState: Sendable, Equatable {
    static let hour: Int64 = 60 * 60 * 1000
    static let day = 24 * hour
    /// How long a message is remembered after it ended, so that it doesn't get a second permit.
    static let memory = 7 * day
    /// This many requests over a limit within an hour, from all agents together, stop all sending.
    static let hitLimit = 10

    struct Entry: Sendable, Equatable {
        var permit: LedgerRecord.Permit
        /// `nil` while the permit is open.
        var outcome: SendOutcome?
        /// From when on the windows are counted. While the permit is open, it counts in all of them.
        var time: Int64

        func counts(within window: Int64, at now: Int64) -> Bool { outcome == nil || now - time <= window }
    }

    private(set) var start: LedgerRecord.Start
    private(set) var nextID: Int64
    /// The time of the latest record.
    private(set) var time: Int64
    private(set) var entries: [Entry] = []
    private(set) var hits: [Int64] = []
    private(set) var stop: StopReason?

    init(start: LedgerRecord.Start) {
        self.start = start
        nextID = start.nextID
        time = start.time
    }

    /// The ledger's time at a reading of the clock.
    ///
    /// Time in which the machine was off, or in which it ran before the ledger was opened again, isn't
    /// known for certain. So it doesn't count, and limits last longer.
    func now(_ reading: LedgerClock.Reading) -> Int64 {
        guard reading.boot == start.boot, reading.elapsed > start.elapsed else { return time }
        return max(time, start.time + (reading.elapsed - start.elapsed))
    }

    // MARK: Records

    /// Returns `false` if the record makes no sense here.
    ///
    /// - Parameter isSnapshot: the record was written together with the start.
    mutating func apply(_ record: LedgerRecord, isSnapshot: Bool = false) -> Bool {
        func isInOrder(_ new: Int64) -> Bool { isSnapshot ? new <= start.time : new >= time }
        switch record {
        case .start: return false
        case .permit(let permit):
            guard isInOrder(permit.time), (1...Int64(SendLimits.ceiling)).contains(permit.count),
                  start.secret != nil || permit.operation == nil,
                  isSnapshot ? permit.id < nextID && permit.id > entries.last?.permit.id ?? -1 : permit.id == nextID
            else { return false }
            entries.append(Entry(permit: permit, outcome: nil, time: permit.time))
            if !isSnapshot { nextID += 1 }
            time = max(time, permit.time)
        case .end(let id, let new, let outcome):
            guard isInOrder(new), let index = openEntry(id), new >= entries[index].time else { return false }
            entries[index].outcome = outcome
            entries[index].time = new
            time = max(time, new)
        case .hit(let new):
            guard isInOrder(new) else { return false }
            hits.append(new)
            time = max(time, new)
        case .stop(let new, let reason):
            guard isInOrder(new), stop == nil else { return false }
            stop = reason
            time = max(time, new)
        case .resume(let new):
            guard isInOrder(new), stop != nil else { return false }
            stop = nil
            hits = []
            time = max(time, new)
        case .time(let new):
            guard isInOrder(new) else { return false }
            time = max(time, new)
        }
        return true
    }

    /// Where the entry is, if its permit is open.
    func openEntry(_ id: Int64) -> Int? {
        entries.lastIndex { $0.permit.id == id && $0.outcome == nil }
    }

    /// Everything that still matters, to start a new file with.
    ///
    /// - Parameter ending: open permits that nobody holds any more. They become unknown.
    func snapshot(at reading: LedgerClock.Reading, ending: Set<Int64>) -> (start: LedgerRecord.Start, records: [LedgerRecord]) {
        let now = now(reading)
        var records: [LedgerRecord] = []
        for entry in entries where entry.counts(within: Self.memory, at: now) {
            records.append(.permit(entry.permit))
            if let outcome = entry.outcome {
                records.append(.end(id: entry.permit.id, time: entry.time, outcome))
            } else if ending.contains(entry.permit.id) {
                records.append(.end(id: entry.permit.id, time: now, .unknown))
            }
        }
        for hit in hits where now - hit <= Self.hour { records.append(.hit(time: hit)) }
        if let stop { records.append(.stop(time: now, stop)) }
        var start = start
        start.generation += 1
        start.nextID = nextID
        start.time = now
        start.boot = reading.boot
        start.elapsed = max(0, reading.elapsed)
        start.lineCount = Int64(records.count)
        return (start, records)
    }

    // MARK: Decisions

    func refusal(of request: PermitRequest, at now: Int64) -> SendRefusal? {
        // First, because it says what became of the message, whatever else holds now.
        if let refusal = repetition(of: request.operation) { return refusal }
        if stop != nil { return .stopped }
        let count = request.recipients.count
        guard count > 0 else { return .noRecipients }
        // First, because a list can be very long.
        guard count <= min(request.limits.recipientsPerMessage, SendLimits.ceiling) else { return .overLimit(.message) }
        var seen: Set<String> = []
        for (index, recipient) in request.recipients.enumerated() {
            // As `Envelope` in SMTP compares them.
            guard seen.insert(recipient.description.lowercased()).inserted else { return .duplicateRecipient(index: index) }
        }
        if let earlier = entries.last(where: { $0.permit.digest == request.digest && $0.outcome != .notSent }) {
            return .alreadyTried(earlier.outcome)
        }

        let agent = Array(request.agent.text.utf8), account = Array(request.account.description.utf8)
        var (agentHour, agentDay, accountDay, serviceDay) = (count, count, count, count)
        for entry in entries where entry.counts(within: Self.day, at: now) {
            let number = Int(entry.permit.count)
            serviceDay += number
            if entry.permit.account == account { accountDay += number }
            if entry.permit.agent == agent {
                agentDay += number
                if entry.counts(within: Self.hour, at: now) { agentHour += number }
            }
        }
        if serviceDay > SendLimits.ceiling { return .overLimit(.serviceDay) }
        if accountDay > request.accountLimit.recipientsPerDay { return .overLimit(.accountDay) }
        if agentDay > request.limits.recipientsPerDay { return .overLimit(.agentDay) }
        if agentHour > request.limits.recipientsPerHour { return .overLimit(.agentHour) }
        return nil
    }

    /// Why the same command may not send again. `nil` if it is new, or if it is certain that nobody got its message.
    private func repetition(of operation: SubmittedOperation) -> SendRefusal? {
        let earlier = entries.filter { $0.permit.operation?.id == operation.id }
        guard earlier.allSatisfy({ $0.permit.operation?.content == operation.content }) else { return .keyReused }
        guard let entry = earlier.last(where: { $0.outcome != .notSent }), let first = entry.permit.operation else { return nil }
        return .repeated(entry.outcome, submitted: first.submitted)
    }

    /// For the next run of the program. An open permit is one that nobody holds any more.
    var sends: [LedgerMemory.Send] {
        entries.compactMap { entry in
            guard let operation = entry.permit.operation, entry.outcome != .notSent else { return nil }
            return .init(
                operation: operation, agent: String(decoding: entry.permit.agent, as: UTF8.self),
                account: String(decoding: entry.permit.account, as: UTF8.self), isCertain: entry.outcome == .sent)
        }
    }

    /// Whether one more request over a limit turns the stop switch on.
    func nextHitStops(at now: Int64) -> Bool {
        hits.count { now - $0 <= Self.hour } + 1 >= Self.hitLimit
    }

    func status(at now: Int64) -> LedgerStatus {
        LedgerStatus(
            stop: stop,
            countedToday: entries.reduce(0) { $0 + ($1.counts(within: Self.day, at: now) ? Int($1.permit.count) : 0) },
            unknown: entries.filter { $0.outcome == .unknown }.map { entry in
                LedgerStatus.UnknownSend(
                    agent: String(decoding: entry.permit.agent, as: UTF8.self),
                    account: String(decoding: entry.permit.account, as: UTF8.self),
                    digest: entry.permit.digest, recipientCount: Int(entry.permit.count), time: entry.permit.wall)
            })
    }
}
