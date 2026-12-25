import AuditLog
import HTTPCore
import MailCore
import Outbox
import Policy
import Synchronization

/// Carries out what people decide in the browser. One task does one thing after the other, inside ``MailBackground``. A page only
/// puts something into the queue, and shows later what came of it.
///
/// **This is the only place that makes an `OwnerProof`, and the only one that turns sending on again.** Both need a
/// ``FreshSignIn``, which only comes from the identity provider. Nothing else may lead here: no agent, no timer, no setting and no command.
/// `scripts/check_rules.py` makes sure that there is one of each.
final class OwnerDecisions: Sendable {
    /// How many decisions may wait.
    static let limit = 256
    /// How many of one person may wait, of those that turn down a message and of the others, each. So nobody can fill the queue, and somebody
    /// with a copied session can't keep the person from approving.
    static let share = 3
    /// How far a provider's clock may be ahead, in seconds.
    static let tolerance: Int64 = 5
    /// How many answers are kept for the pages.
    static let answerLimit = 200
    /// How old the state of the ledger may be when a page shows it, in seconds.
    static let stateAge: Int64 = 5

    enum Decision: Sendable {
        case signedIn(FreshSignIn)
        case reject(OutboxID, by: PersonID)
        case readState
    }

    /// What a page says about the last decision on a message, or on turning sending on.
    enum Answer: Sendable, Equatable {
        case beingChecked
        case done
        case turnedDown
        /// They turned it down while it was on its way. Whether it went out isn't known here.
        case beingSent
        /// Nothing was approved. It has the reason.
        case refused(Reason)
    }

    enum Reason: Sendable, Equatable, CaseIterable {
        case notWaiting, cancelled, tooOld, clock, used, tooMany, noFile, noRecord, notStopped, ledger
    }

    /// Whether mail can be sent, for the owner of the server.
    enum SendingState: Sendable, Equatable {
        case works
        /// The mark is for one stop only.
        case stopped(byLimits: Bool, mark: String)
        case unavailable
    }

    /// One decision that waits or is being carried out.
    private struct Pending: Hashable {
        let key: String
        let person: PersonID
    }

    private struct State {
        /// With whether it turns a message down.
        var pending: [Pending: Bool] = [:]
        var isReading = false
        /// Each is only for the person who decided.
        var answers: [String: (answer: Answer, person: PersonID)] = [:]
        /// The keys of `answers`, the oldest first.
        var order: [String] = []
        var sending: (state: SendingState, readAt: Int64)?
        /// Different after each time that sending was turned on. Random, so that nothing from before a restart fits.
        var mark = randomMark()
    }

    private static let sendingKey = "sending"

    private let directory: PeopleDirectory
    private let outbox: MessageOutbox
    private let ledger: SendLedger
    private let log: AuditLog
    private let used: UsedSignIns
    private let now: @Sendable () -> Int64
    private let reports: FewReports
    /// Of their own, because somebody with a copied session can cause many.
    private let overlaps: FewReports
    private let decisions = BoundedAsyncQueue<Decision>(capacity: limit)
    private let state = Mutex(State())

    init(
        directory: PeopleDirectory, outbox: MessageOutbox, ledger: SendLedger, log: AuditLog, used: UsedSignIns, now: @escaping @Sendable () -> Int64,
        report: @escaping @Sendable (String) -> Void
    ) {
        (self.directory, self.outbox, self.ledger, self.log, self.used, self.now) = (directory, outbox, ledger, log, used, now)
        (reports, overlaps) = (FewReports(now: now, report), FewReports(now: now, report))
    }

    private static func randomMark() -> String { String(UInt64.random(in: 0 ... .max), radix: 16) }

    // MARK: Called by the pages. Nothing waits.

    /// Call it before somebody is sent to the provider, which may only happen if the answer has a mark.
    func ask(for action: OwnerAction, by member: Member, at time: Int64) -> PeopleDirectory.Asked {
        let asked = directory.ask(for: action, by: member.person.id, at: time)
        if asked == .overlap {
            overlaps.add("\(ShownText.quoted(member.person.name)) asked to approve two things at once, and both were cancelled. They can approve nothing for "
                + "\(PeopleDirectory.questionLifetime / 60) minutes. If they didn't do that, somebody else has a copy of their session")
        }
        return asked
    }

    /// The person couldn't be sent to the provider.
    func withdraw(_ mark: String, for action: OwnerAction, by member: Member) { _ = directory.close(mark, for: action, by: member.person.id, at: now()) }

    /// Returns `false` if too much is waiting, or a decision on the same message. Then nothing is approved.
    func add(_ decision: Decision) -> Bool {
        let pending: Pending, isRejection: Bool
        switch decision {
        case .signedIn(let fresh): (pending, isRejection) = (Pending(key: Self.key(of: fresh.action), person: fresh.person), false)
        case .reject(let id, let person): (pending, isRejection) = (Pending(key: id.description, person: person), true)
        case .readState:
            guard state.withLock({ state in
                defer { state.isReading = true }
                return !state.isReading
            }) else { return true }
            guard decisions.trySend(decision) else {
                state.withLock { $0.isReading = false }
                return false
            }
            return true
        }
        let hasRoom = state.withLock { state in
            guard state.pending[pending] == nil,
                  state.pending.count(where: { $0.key.person == pending.person && $0.value == isRejection }) < Self.share else { return false }
            state.pending[pending] = isRejection
            return true
        }
        guard hasRoom else { return false }
        // Before the task can answer.
        note(.beingChecked, for: pending.key, pending.person)
        guard decisions.trySend(decision) else {
            forget(pending.key)
            state.withLock { $0.pending[pending] = nil }
            return false
        }
        return true
    }

    /// `nil` also if somebody else decided.
    func answer(for message: String, to person: PersonID) -> Answer? {
        state.withLock { state in state.answers[message].flatMap { $0.person == person ? $0.answer : nil } }
    }

    func answerForSending(to person: PersonID) -> Answer? { answer(for: Self.sendingKey, to: person) }

    /// `nil` if it has to be read first, which this starts. Then ask again in a moment.
    var sendingState: SendingState? {
        let time = now()
        let known = state.withLock { state in state.sending.flatMap { abs(time - $0.readAt) <= Self.stateAge ? $0.state : nil } }
        if known == nil { _ = add(.readState) }
        return known
    }

    private static func key(of action: OwnerAction) -> String {
        switch action {
        case .approve(let message, _): message
        case .continueSending: sendingKey
        }
    }

    private func note(_ answer: Answer, for key: String, _ person: PersonID) {
        state.withLock { state in
            if state.answers.updateValue((answer, person), forKey: key) == nil { state.order.append(key) }
            if state.order.count > Self.answerLimit { state.answers[state.order.removeFirst()] = nil }
        }
    }

    /// The task is done with a decision.
    private func settle(_ answer: Answer, for key: String, _ person: PersonID) {
        note(answer, for: key, person)
        state.withLock { $0.pending[Pending(key: key, person: person)] = nil }
    }

    private func forget(_ key: String) {
        state.withLock { state in
            state.answers[key] = nil
            state.order.removeAll { $0 == key }
        }
    }

    // MARK: The task

    /// Works until ``stop()``, and then through what still waits.
    func run() async {
        while let decision = await decisions.next() {
            switch decision {
            case .signedIn(let fresh):
                let answer: Answer
                switch fresh.action {
                case .approve(let message, let digest): answer = await approve(message, MessageDigest(digest), fresh)
                case .continueSending(let mark): answer = await continueSending(mark, fresh)
                }
                settle(answer, for: Self.key(of: fresh.action), fresh.person)
            case .reject(let id, let person): settle(await reject(id, by: person), for: id.description, person)
            case .readState: await readState()
            }
        }
    }

    func stop() { decisions.finish() }

    /// In doubt, nothing is approved. Every refusal is written down.
    private func approve(_ message: String, _ digest: MessageDigest, _ fresh: FreshSignIn) async -> Answer {
        // First, and only now: it may have been cancelled while this waited in the queue. Whatever comes next, it is answered.
        let wasOpen = directory.close(fresh.mark, for: fresh.action, by: fresh.person, at: now())
        let found = outbox.items().first { $0.id.description == message }
        func refuse(_ reason: Reason, _ words: AuditRecord.Reason) async -> Answer {
            let preview = found?.preview
            let people = preview.map { ($0.to + $0.cc).map(\.address) + $0.bcc } ?? []
            await record(
                .approve(to: people), .refused(words), fresh.person, agent: found?.submitter.agent, account: found?.submitter.account, digest)
            return .refused(reason)
        }
        // Whose message it is now, not when they asked.
        guard let member = directory.member(fresh.person) else { return await refuse(.notWaiting, .unknownPerson) }
        guard let item = found else { return await refuse(.notWaiting, .notFound) }
        guard member.accounts.contains(item.submitter.account), let person = member.auditPerson else { return await refuse(.notWaiting, .otherPerson) }
        guard item.digest == digest, item.status == .waitingForApproval else { return await refuse(.notWaiting, .notApproved) }
        guard wasOpen else { return await refuse(.cancelled, .signInCancelled) }
        if let (reason, words) = await reasonToRefuse(fresh) { return await refuse(reason, words) }
        // Writing it down took a while.
        guard directory.member(fresh.person)?.accounts.contains(item.submitter.account) == true else { return await refuse(.notWaiting, .unknownPerson) }
        do throws(OutboxRefusal) {
            try await outbox.approve(OwnerProof(id: item.id, digest: digest, person: person))
            return .done
        } catch .notRecorded { return .refused(.noRecord) } catch { return await refuse(.notWaiting, .notApproved) }
    }

    /// Only for the person who owns the server.
    private func continueSending(_ mark: String, _ fresh: FreshSignIn) async -> Answer {
        let wasOpen = directory.close(fresh.mark, for: fresh.action, by: fresh.person, at: now())
        func refuse(_ reason: Reason, _ words: AuditRecord.Reason) async -> Answer {
            await record(.continueSending, .refused(words), fresh.person)
            return .refused(reason)
        }
        func isOwner() -> Bool { directory.member(fresh.person)?.person.isOwner == true }
        guard isOwner() else { return await refuse(.notStopped, .otherPerson) }
        // The stop that they saw, and not one that came after sending was turned on in the meantime.
        guard state.withLock({ $0.mark }) == mark else { return await refuse(.notStopped, .notStopped) }
        do throws(LedgerError) {
            guard try await ledger.status().stop != nil else { return await refuse(.notStopped, .notStopped) }
        } catch { return await refuse(.ledger, .ledgerUnavailable) }
        guard wasOpen else { return await refuse(.cancelled, .signInCancelled) }
        if let (reason, words) = await reasonToRefuse(fresh) { return await refuse(reason, words) }
        guard isOwner() else { return await refuse(.notStopped, .otherPerson) }
        guard await record(.continueSending, .allowed, fresh.person) else { return .refused(.noRecord) }
        do throws(LedgerError) { try await ledger.resume() } catch {
            await record(.continueSending, .failed(.ledgerUnavailable), fresh.person)
            await readState()
            return .refused(.ledger)
        }
        state.withLock { $0.mark = Self.randomMark() }
        await readState()
        return .done
    }

    /// Whether the sign-in is recent and wasn't used before. Afterwards it is used, whatever happens next.
    ///
    /// It must have come after the question, without any tolerance. PhotonHTTP alone allows a minute, and then a provider that doesn't
    /// ask again could pass off a sign-in from just before. So the provider's clock must not be behind PhotonMail's. If it is ahead, an
    /// earlier sign-in can look like a later one. So it may be ahead only a little, and no sign-in counts that was known before.
    private func reasonToRefuse(_ fresh: FreshSignIn) async -> (Reason, AuditRecord.Reason)? {
        guard fresh.signedInAt >= fresh.askedAt else { return (.tooOld, .signInTooOld) }
        guard fresh.signedInAt <= fresh.arrivedAt.addingReportingOverflow(Self.tolerance).partialValue else {
            // It must not count for a later question either, once PhotonMail's clock is there.
            directory.noteSignIn(of: fresh.person, at: fresh.signedInAt)
            return (.clock, .signInInFuture)
        }
        guard fresh.signedInAt > directory.lastSignIn(of: fresh.person) ?? .min else { return (.tooOld, .signInTooOld) }
        do throws(UsedSignIns.Problem) {
            try await used.use(fresh.id, of: fresh.person, signedInAt: fresh.signedInAt, at: now(), isOwner: directory.member(fresh.person)?.person.isOwner == true)
            return nil
        } catch {
            switch error {
            case .used: return (.used, .signInUsed)
            case .tooMany:
                reports.add("somebody can't approve anything more for now: one person can use \(UsedSignIns.personLimit) sign-ins in a day, and all together "
                    + "\(UsedSignIns.limit)")
                return (.tooMany, .signInNotRecorded)
            case .file(let problem):
                reports.add("nothing can be approved, because of the file \"\(UsedSignIns.name)\" in the dataFolder: \(UsedSignIns.words(for: problem))")
                return (.noFile, .signInNotRecorded)
            }
        }
    }

    /// It only stops something, so a session is enough.
    private func reject(_ id: OutboxID, by person: PersonID) async -> Answer {
        guard let member = directory.member(person), let item = outbox.items().first(where: { $0.id == id }),
              member.accounts.contains(item.submitter.account)
        else { return .refused(.notWaiting) }
        do throws(OutboxRefusal) {
            let withdrawal = try await outbox.reject(id, by: member.auditPerson)
            return withdrawal == .removed ? .turnedDown : .beingSent
        } catch { return .refused(.notWaiting) }
    }

    private func readState() async {
        let found: SendingState
        do throws(LedgerError) {
            let stop = try await ledger.status().stop
            found = stop.map { .stopped(byLimits: $0 == .limits, mark: state.withLock { $0.mark }) } ?? .works
        } catch { found = .unavailable }
        let time = now()
        state.withLock { ($0.sending, $0.isReading) = ((found, time), false) }
    }

    @discardableResult
    private func record(
        _ action: AuditRecord.Action, _ result: AuditRecord.Result, _ id: PersonID, agent: AuditRecord.AgentName? = nil,
        account: Policy.AccountName? = nil, _ digest: MessageDigest? = nil
    ) async -> Bool {
        let name = directory.member(id)?.person.name
        guard let person = try? AuditRecord.Person(name: name, issuer: id.issuer, subject: id.subject) else { return false }
        do throws(AuditLogError) {
            try await log.record(AuditRecord(
                time: now(), agent: agent, account: try account.map { account throws(AuditLogError) in try .init(account.description) }, action: action,
                subject: .account, result: result, digest: digest?.words, person: person))
            return true
        } catch { return false }
    }
}
