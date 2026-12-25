package import AuditLog
import HTTPCore
import MailCore
package import Policy
import Synchronization

/// Holds messages until they may be sent, and sends each at most once.
///
/// An agent's message is written out in full, waits for the owner's approval of exactly those bytes and
/// recipients, and then goes out through the ledger. A role that needs no approval skips only the waiting.
///
/// - **In memory only.** A restart drops every message, and none is sent then.
/// - **One attempt.** Once ``send(_:through:)`` has begun, the message is gone from here afterwards, whatever
///   happened. A refused one never waits for a better moment, and an unknown one is never tried again.
/// - **No record, no step.** Taking a message in, approving and sending are recorded first. What makes sending
///   less likely (cancelling, rejecting, expiring) holds even if the record fails.
///
/// All calls but the ones that only look wait for the disk, so an HTTP handler must never make one.
package final class MessageOutbox: Sendable {
    package struct Settings: Sendable {
        /// Messages from all agents together, and from one agent.
        package var messages = 50
        package var messagesPerAgent = 10
        /// Bytes of finished messages. With what is kept for showing, memory is at most about twice that.
        package var bytes = 100 * 1024 * 1024
        package var bytesPerAgent = 30 * 1024 * 1024
        /// How long a message waits for its approval.
        package var waitingTime = Duration.seconds(24 * 60 * 60)
        /// How long an approval is good for. Also how soon a message that needs none must be sent.
        package var approvalTime = Duration.seconds(15 * 60)
        /// Only tests have another one.
        var clock = LedgerClock.system

        package init() {}
    }

    package enum Status: Sendable, Equatable {
        case waitingForApproval
        /// Approved, or needs no approval. ``MessageOutbox/send(_:through:)`` may be called.
        case ready
        case sending
    }

    /// A message as the owner sees it.
    package struct Item: Sendable {
        package let id: OutboxID
        package let submitter: Submitter
        package let status: Status
        /// Of the exact bytes and the envelope.
        package let digest: MessageDigest
        package let preview: MessagePreview
        /// How long until it expires. Zero while it is being sent.
        package let timeLeft: Duration
    }

    package struct Expired: Sendable, Equatable {
        package let id: OutboxID
        package let submitter: Submitter
    }

    /// A message that ``removeAll(in:)`` took out.
    package struct Dropped: Sendable {
        fileprivate let entry: Entry
    }

    package enum Withdrawal: Sendable, Equatable {
        case removed
        /// It is on its way. It is held back if it isn't out yet; the result of sending tells.
        case beingSent
    }

    package struct SendReport: Sendable, Equatable {
        package let delivery: Delivery
        /// Why it was held back, if that is known.
        package let heldBack: OutboxRefusal?
        /// Both the ledger and the audit log have the result. If not, the ledger tries again by itself, and
        /// after a crash it takes the message for unknown.
        package let isRecorded: Bool
    }

    fileprivate struct Entry: Sendable {
        let submitter: Submitter
        let subject: AuditRecord.Subject
        let operation: SubmittedOperation
        let request: SendRequest
        let message: FinalMessage
        let preview: MessagePreview
        let report: @Sendable (Progress) -> Void
        var status: Status
        /// When the status began, in milliseconds of the clock that nobody can set.
        var since: Int64
        /// By the owner. Without it, the role must need no approval, both at the start and at the end.
        var isApproved = false
        /// It had expired when sending began.
        var isExpired = false
        /// Taken back or turned down while it was being sent.
        var withdrawal: Progress.Ending?
    }

    /// Room that a message takes, from before it is written until it is gone.
    private struct Place: Sendable {
        let agent: AuditRecord.AgentName
        let bytes: Int
    }

    private struct State: Sendable {
        var places: [OutboxID: Place] = [:]
        var entries: [OutboxID: Entry] = [:]

        mutating func remove(_ id: OutboxID) {
            places[id] = nil
            entries[id] = nil
        }
    }

    private let ledger: SendLedger
    private let write: @Sendable (AuditRecord) async throws(AuditLogError) -> Void
    private let settings: Settings
    private let clock: LedgerClock
    private let authorize: @Sendable (Submitter) -> SendAuthority?
    /// Never held while waiting, or together with another lock.
    private let state = Mutex(State())

    /// - Parameter authorize: the role that the submitter has **now**, for its account, or `nil` if there is
    ///   none or if its token was revoked. It is asked at each step and must answer at once.
    package convenience init(
        ledger: SendLedger, log: AuditLog, settings: Settings = Settings(),
        authorize: @escaping @Sendable (Submitter) -> SendAuthority?
    ) {
        self.init(
            ledger: ledger, settings: settings, clock: settings.clock,
            write: { (record) async throws(AuditLogError) in try await log.record(record) }, authorize: authorize)
    }

    init(
        ledger: SendLedger, settings: Settings, clock: LedgerClock,
        write: @escaping @Sendable (AuditRecord) async throws(AuditLogError) -> Void,
        authorize: @escaping @Sendable (Submitter) -> SendAuthority?
    ) {
        precondition(settings.messages > 0 && settings.messagesPerAgent > 0 && settings.bytes > 0 && settings.bytesPerAgent > 0)
        self.ledger = ledger
        self.settings = settings
        self.clock = clock
        self.write = write
        self.authorize = authorize
    }

    // MARK: For agents

    /// Checks the message, writes it out and keeps it. Returns what it waits for.
    package func submit(_ submission: Submission) async throws(OutboxRefusal) -> (id: OutboxID, status: Status) {
        let request = SendRequest(
            account: submission.submitter.account, to: submission.message.to, cc: submission.message.cc, bcc: submission.message.bcc,
            composition: submission.composition)
        let id = OutboxID()
        var digest: MessageDigest?
        do throws(OutboxRefusal) {
            let status = try await hold(submission, request, as: id, digest: &digest)
            return (id, status)
        } catch {
            state.withLock { $0.remove(id) }
            let people = (request.to + request.cc + request.bcc).map(\.address)
            await noteRefusal(error, .submit(to: people), submission.submitter, submission.subject, digest)
            throw error
        }
    }

    private func hold(
        _ submission: Submission, _ request: SendRequest, as id: OutboxID, digest: inout MessageDigest?
    ) async throws(OutboxRefusal) -> Status {
        // First, because it is cheap and there may be very many recipients.
        let (authority, approval) = try decide(submission.submitter, request)
        if submission.message.thread != nil, case .new = submission.composition { throw .threadWithoutReply }

        let writer: MessageWriter
        do { writer = try MessageWriter(submission.message, stamp: submission.stamp) } catch { throw .message(error) }
        await removeExpired()
        try takePlace(id, Place(agent: submission.submitter.agent, bytes: writer.size))
        let message: FinalMessage
        do { message = try await FinalMessage(writer, contents: submission.contents) } catch { throw .message(error) }
        digest = message.digest
        let preview = try await MessagePreview(
            message, composition: submission.composition, hasHiddenCharacters: writer.textHasInvisibleCharacters)

        // So that the owner isn't asked about a message that can't go out. It is checked again at the end.
        let permitRequest = try permitRequest(for: message, submission.operation, submission.submitter, authority)
        if let refusal = await ledger.refusal(of: permitRequest) { throw .ledger(refusal) }
        try await record(.submit(to: message.recipients), .allowed, submission.submitter, submission.subject, message.digest)

        let entry = Entry(
            submitter: submission.submitter, subject: submission.subject, operation: submission.operation, request: request, message: message,
            preview: preview, report: submission.report, status: approval == .never ? .ready : .waitingForApproval, since: now)
        let isNew = state.withLock { state in
            guard !state.entries.values.contains(where: {
                $0.message.digest == message.digest || $0.operation.id == submission.operation.id
            }) else { return false }
            state.entries[id] = entry
            return true
        }
        guard isNew else { throw .alreadyWaiting }
        // The agent may have lost its token since the check above, and then ``removeAll(in:)`` may have come too early.
        guard authorize(submission.submitter) != nil else { throw .notAuthorized }
        if entry.status == .ready { entry.report(.ready(id)) }
        return entry.status
    }

    private func takePlace(_ id: OutboxID, _ place: Place) throws(OutboxRefusal) {
        let isFree = state.withLock { state in
            var (count, bytes, agentCount, agentBytes) = (1, place.bytes, 1, place.bytes)
            for other in state.places.values {
                count += 1
                bytes += other.bytes
                guard other.agent == place.agent else { continue }
                agentCount += 1
                agentBytes += other.bytes
            }
            guard count <= settings.messages, bytes <= settings.bytes,
                  agentCount <= settings.messagesPerAgent, agentBytes <= settings.bytesPerAgent else { return false }
            state.places[id] = place
            return true
        }
        guard isFree else { throw .tooManyWaiting }
    }

    /// Takes a message back. Throws ``OutboxRefusal/notFound`` for a message of another agent too.
    package func cancel(_ id: OutboxID, by agent: AuditRecord.AgentName) async throws(OutboxRefusal) -> Withdrawal {
        try await withdraw(id, of: agent, .cancelled) { .cancel(to: $0) }
    }

    // MARK: For the owner

    /// All messages. Only for the owner: a preview shows what an agent wrote.
    package func items() -> [Item] {
        let now = self.now
        return state.withLock { $0.entries }.compactMap { (id, entry) -> Item? in
            let left = timeLeft(entry, at: now)
            guard left > 0 || entry.status == .sending else { return nil }
            return Item(
                id: id, submitter: entry.submitter, status: entry.status, digest: entry.message.digest, preview: entry.preview,
                timeLeft: .milliseconds(entry.status == .sending ? 0 : left))
        }
    }

    /// Lets one exact message be sent once, soon. See ``OwnerProof`` for who may call it.
    ///
    /// The role, the limits, the ledger and the stop switch still decide when it is sent.
    package func approve(_ proof: consuming OwnerProof) async throws(OutboxRefusal) {
        let (id, digest) = (proof.id, proof.digest)
        let entry = try waitingEntry(id, digest)
        try await record(.approve(to: entry.message.recipients), .allowed, entry.submitter, entry.subject, digest, proof.person)
        // It may have expired or been cancelled while the record was written, or approved by another call.
        let now = self.now
        try change { (state) throws(OutboxRefusal) in
            var entry = try waitingEntry(id, digest, in: state, at: now)
            (entry.status, entry.isApproved, entry.since) = (.ready, true, now)
            state.entries[id] = entry
        }
        entry.report(.ready(id))
    }

    private func waitingEntry(_ id: OutboxID, _ digest: MessageDigest) throws(OutboxRefusal) -> Entry {
        let now = self.now
        return try change { (state) throws(OutboxRefusal) in try waitingEntry(id, digest, in: state, at: now) }
    }

    private func waitingEntry(
        _ id: OutboxID, _ digest: MessageDigest, in state: State, at now: Int64
    ) throws(OutboxRefusal) -> Entry {
        guard let entry = state.entries[id] else { throw .notFound }
        guard entry.status == .waitingForApproval else { throw .alreadyUsed }
        guard timeLeft(entry, at: now) > 0 else { throw .expired }
        guard entry.message.digest == digest else { throw .otherMessage }
        return entry
    }

    /// Turns a message down. It needs no proof, because it only stops something. Don't offer it to agents.
    package func reject(_ id: OutboxID, by person: AuditRecord.Person?) async throws(OutboxRefusal) -> Withdrawal {
        try await withdraw(id, of: nil, .rejected, person) { .reject(to: $0) }
    }

    // MARK: Leaving without being sent

    private func withdraw(
        _ id: OutboxID, of agent: AuditRecord.AgentName?, _ ending: Progress.Ending, _ person: AuditRecord.Person? = nil,
        _ action: ([EmailAddress]) -> AuditRecord.Action
    ) async throws(OutboxRefusal) -> Withdrawal {
        let found = state.withLock { state -> Entry? in
            guard let entry = state.entries[id], agent == nil || entry.submitter.agent == agent else { return nil }
            // The first one says how it ends.
            if entry.status == .sending { state.entries[id]?.withdrawal = entry.withdrawal ?? ending } else { state.remove(id) }
            return entry
        }
        guard let entry = found else { throw .notFound }
        let isBeingSent = entry.status == .sending
        // Once is enough. Otherwise somebody could fill the log while a message is on its way.
        guard entry.withdrawal == nil else { return .beingSent }
        // It holds already, so a failed record changes nothing.
        try? await record(
            action(entry.message.recipients), isBeingSent ? .allowed : .done, entry.submitter, entry.subject, entry.message.digest, person)
        // Sending it reports the end otherwise.
        if !isBeingSent { entry.report(.ended(ending)) }
        return isBeingSent ? .beingSent : .removed
    }

    /// Drops every message of these accounts at once, because their person may not use PhotonMail any more. Doesn't wait.
    /// Revoke the tokens first, so that none comes after it. One that is being sent is held back if it isn't out yet.
    ///
    /// Give the result to ``record(_:of:)``.
    package func removeAll(in accounts: Set<Policy.AccountName>) -> [Dropped] {
        let dropped = state.withLock { state in
            let found = state.entries.filter { accounts.contains($0.value.submitter.account) }
            for (id, entry) in found {
                if entry.status == .sending { state.entries[id]?.withdrawal = entry.withdrawal ?? .rejected } else { state.remove(id) }
            }
            return found.values.map { Dropped(entry: $0) }
        }
        for dropped in dropped where dropped.entry.status != .sending { dropped.entry.report(.ended(.rejected)) }
        return dropped
    }

    /// Writes down what ``removeAll(in:)`` did. It holds without that.
    package func record(_ dropped: [Dropped], of person: AuditRecord.Person) async {
        for entry in dropped.map(\.entry) {
            try? await record(
                .drop(to: entry.message.recipients), entry.status == .sending ? .allowed : .done, entry.submitter, entry.subject,
                entry.message.digest, person)
        }
    }

    /// Drops the messages that waited too long, and returns them so that their agents can be told. Nothing
    /// depends on when it is called: an expired message is never sent.
    @discardableResult
    package func removeExpired() async -> [Expired] {
        let now = self.now
        let expired = state.withLock { state in
            let expired = state.entries.filter { $0.value.status != .sending && timeLeft($0.value, at: now) <= 0 }
            for id in expired.keys { state.remove(id) }
            return expired
        }
        for entry in expired.values {
            try? await record(.expire(to: entry.message.recipients), .done, entry.submitter, entry.subject, entry.message.digest)
            entry.report(.ended(.expired))
        }
        return expired.map { Expired(id: $0.key, submitter: $0.value.submitter) }
    }

    // MARK: Sending

    /// Sends a message that is ``Status/ready``, once. Open the connection first, so that a server that
    /// can't be reached doesn't use up the approval.
    ///
    /// Throws if nothing was handed to `sender`. Unless it is ``OutboxRefusal/notApproved``, the message is
    /// gone from here in every case.
    ///
    /// Cancelling the task doesn't leave the result open: `sender` then says what became of the message.
    package nonisolated(nonsending) func send(_ id: OutboxID, through sender: some MessageSender) async throws(OutboxRefusal) -> SendReport {
        let entry = try begin(id)
        do throws(OutboxRefusal) {
            let report = try await send(entry, id, through: sender)
            end(entry, id, report.delivery, report.heldBack)
            return report
        } catch {
            end(entry, id, .notSent(.heldBack), error)
            throw error
        }
    }

    /// The message leaves the outbox, whatever happened.
    private func end(_ entry: Entry, _ id: OutboxID, _ delivery: Delivery, _ heldBack: OutboxRefusal?) {
        let withdrawal = state.withLock { state in
            defer { state.remove(id) }
            return state.entries[id]?.withdrawal
        }
        let ending: Progress.Ending = switch (delivery, heldBack) {
        case (.sent, _): .sent
        case (.unknown, _): .unknown
        case (.notSent, .expired): .expired
        case (.notSent, _): withdrawal ?? .notSent
        }
        entry.report(.ended(ending))
    }

    private nonisolated(nonsending) func send(
        _ entry: Entry, _ id: OutboxID, through sender: some MessageSender
    ) async throws(OutboxRefusal) -> SendReport {
        let message = entry.message
        let action = AuditRecord.Action.send(to: message.recipients)

        let permit = try await permit(for: entry, id, action)
        let approved = ApprovedMessage(message, permit: permit) { [self] in reasonToHold(id, entry) == nil }
        let delivery = await sender.send(approved)
        let heldBack = delivery == .notSent(.heldBack) ? reasonToHold(id, entry) ?? .ledger(.stopped) : nil

        // The ledger first: it decides whether this message can ever get another permit.
        var isRecorded = true
        do throws(LedgerError) { try await approved.finish(delivery.outcome) } catch { isRecorded = false }
        do throws(OutboxRefusal) {
            try await record(action, delivery.auditResult(heldBack), entry.submitter, entry.subject, message.digest)
        } catch { isRecorded = false }
        await sender.quit()
        return SendReport(delivery: delivery, heldBack: heldBack, isRecorded: isRecorded)
    }

    /// Uses up the approval, so no second call gets past here.
    private func begin(_ id: OutboxID) throws(OutboxRefusal) -> Entry {
        let now = self.now
        return try change { (state) throws(OutboxRefusal) in
            guard var entry = state.entries[id] else { throw .notFound }
            switch entry.status {
            case .waitingForApproval: throw .notApproved
            case .sending: throw .alreadyUsed
            case .ready: break
            }
            // An expired one is refused in the next step, which also records it.
            entry.isExpired = timeLeft(entry, at: now) <= 0
            entry.status = .sending
            state.entries[id] = entry
            return entry
        }
    }

    /// Records a refusal too.
    private func permit(for entry: Entry, _ id: OutboxID, _ action: AuditRecord.Action) async throws(OutboxRefusal) -> SendPermit {
        do throws(OutboxRefusal) {
            return try await checkedPermit(for: entry, id, action)
        } catch {
            await noteRefusal(error, action, entry.submitter, entry.subject, entry.message.digest)
            throw error
        }
    }

    /// The last checks, the audit record and the permit, in this order.
    private func checkedPermit(
        for entry: Entry, _ id: OutboxID, _ action: AuditRecord.Action
    ) async throws(OutboxRefusal) -> SendPermit {
        if let reason = reasonToHold(id, entry) { throw reason }
        let (authority, _) = try decide(entry.submitter, entry.request)
        try await record(action, .allowed, entry.submitter, entry.subject, entry.message.digest)
        let permit = try await ledgerPermit(try permitRequest(for: entry.message, entry.operation, entry.submitter, authority))
        // Both calls waited for the disk. What changed since then counts too.
        if let reason = reasonToHold(id, entry) {
            try? await permit.finish(.notSent)
            throw reason
        }
        return permit
    }

    private func ledgerPermit(_ request: PermitRequest) async throws(OutboxRefusal) -> SendPermit {
        do throws(SendRefusal) { return try await ledger.permit(for: request) } catch { throw .ledger(error) }
    }

    /// Why this message may not go out now, apart from what the ledger knows. Doesn't wait.
    private func reasonToHold(_ id: OutboxID, _ entry: Entry) -> OutboxRefusal? {
        if entry.isExpired { return .expired }
        if state.withLock({ $0.entries[id].map { $0.withdrawal != nil } ?? true }) { return .cancelled }
        do throws(OutboxRefusal) {
            let (_, approval) = try decide(entry.submitter, entry.request)
            return approval == .never || entry.isApproved ? nil : .approvalNowNeeded
        } catch { return error }
    }

    // MARK: Parts

    private var now: Int64 { clock.read().elapsed }

    /// The role now, and whether it needs an approval.
    private func decide(
        _ submitter: Submitter, _ request: SendRequest
    ) throws(OutboxRefusal) -> (SendAuthority, SendLimits.Approval) {
        guard let authority = authorize(submitter) else { throw .notAuthorized }
        switch authority.role.decide(request, now: clock.read().wall) {
        case .allowed(let approval): return (authority, approval)
        case .refused(let refusal): throw .role(refusal)
        }
    }

    private func permitRequest(
        for message: FinalMessage, _ operation: SubmittedOperation, _ submitter: Submitter, _ authority: SendAuthority
    ) throws(OutboxRefusal) -> PermitRequest {
        guard let limits = authority.role.sending else { throw .role(.actionNotGranted(.send)) }
        return PermitRequest(
            agent: submitter.agent, account: submitter.account, digest: message.digest, recipients: message.recipients,
            limits: limits, accountLimit: authority.accountLimit, operation: operation)
    }

    /// Milliseconds, 0 or less if it has expired. If the clock went back, nothing is certain, so it has.
    private func timeLeft(_ entry: Entry, at now: Int64) -> Int64 {
        let limit = entry.status == .waitingForApproval ? settings.waitingTime : settings.approvalTime
        let passed = now - entry.since
        return passed < 0 ? 0 : limit.inMilliseconds - passed
    }

    private func change<T: Sendable>(_ body: (inout State) throws(OutboxRefusal) -> T) throws(OutboxRefusal) -> T {
        try state.withLock { (state) throws(OutboxRefusal) in try body(&state) }
    }

    private func record(
        _ action: AuditRecord.Action, _ result: AuditRecord.Result, _ submitter: Submitter, _ subject: AuditRecord.Subject,
        _ digest: MessageDigest?, _ person: AuditRecord.Person? = nil
    ) async throws(OutboxRefusal) {
        do throws(AuditLogError) {
            try await write(AuditRecord(
                time: clock.read().wall, agent: submitter.agent, account: .init(submitter.account.description), action: action,
                subject: subject, result: result, digest: digest?.words, person: person))
        } catch { throw .notRecorded(error) }
    }

    /// Nothing happens in any case, so a failed record changes nothing.
    private func noteRefusal(
        _ refusal: OutboxRefusal, _ action: AuditRecord.Action, _ submitter: Submitter, _ subject: AuditRecord.Subject,
        _ digest: MessageDigest?
    ) async {
        guard let reason = refusal.auditReason else { return }
        try? await record(action, .refused(reason), submitter, subject, digest)
    }
}

extension Delivery {
    /// - Parameter heldBack: why, if it was held back.
    fileprivate func auditResult(_ heldBack: OutboxRefusal?) -> AuditRecord.Result {
        switch self {
        case .sent: .done
        case .unknown: .unknown
        case .notSent(.heldBack): .failed(heldBack?.auditReason ?? .sendingStopped)
        case .notSent(.serverUnavailable): .failed(.mailServerUnavailable)
        case .notSent(.serverRefused): .failed(.mailServerRefused)
        case .notSent(.badMessage): .failed(.unreadable)
        }
    }
}

extension Duration {
    fileprivate var inMilliseconds: Int64 {
        let (seconds, attoseconds) = components
        return seconds * 1000 + attoseconds / 1_000_000_000_000_000
    }
}
