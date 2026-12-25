import AuditLog
import HTTPCore
import Outbox
import Synchronization

/// Does what the pages for people can't wait for: it writes to the audit log and to the file of secrets. It has a task of its own,
/// which runs inside ``MailBackground``.
///
/// A page only puts something into a queue here. If that is full, the page refuses, so nobody signs in unnoticed.
final class PeopleDesk: Sendable {
    /// How many things may wait.
    static let limit = 64
    /// The most identities that the owner is told about in one run, and the most refused sign-ins that are written down. Anybody with
    /// an account at the provider can cause them.
    static let strangerLimit = 20, refusalLimit = 1000

    enum Task: Sendable {
        case record(AuditRecord)
        /// Somebody was taken out of the configuration, with these messages.
        case ended(AuditRecord.Person, [MessageOutbox.Dropped])
        /// No cookie from before may work after the next start.
        case replaceKey
    }

    private struct Strangers {
        var known: Set<PersonID> = []
        var refusals = 0
    }

    private let log: AuditLog
    private let outbox: MessageOutbox?
    private let file: SignInFile
    private let now: @Sendable () -> Int64
    private let report: @Sendable (String) -> Void
    private let tasks = BoundedAsyncQueue<Task>(capacity: limit)
    private let strangers = Mutex(Strangers())

    init(
        log: AuditLog, outbox: MessageOutbox?, file: SignInFile, now: @escaping @Sendable () -> Int64, report: @escaping @Sendable (String) -> Void
    ) {
        (self.log, self.outbox, self.file, self.now, self.report) = (log, outbox, file, now, report)
    }

    // MARK: Called by the pages and the reload. Nothing waits.

    /// Somebody from the configuration signed in. If it returns `false`, don't let them in.
    func noteSignIn(of member: Member) -> Bool {
        guard let person = member.auditPerson else { return false }
        return noteSignIn(of: person, .allowed)
    }

    /// Somebody signed in at the provider who may not come in. The owner is told once who it is, because it may be
    /// themselves, before the first person is in the configuration.
    func noteStranger(_ id: PersonID) {
        guard let person = try? AuditRecord.Person(name: nil, issuer: id.issuer, subject: id.subject) else { return }
        let (isNew, isWritten) = strangers.withLock { strangers in
            strangers.refusals += 1
            return (
                strangers.known.count < Self.strangerLimit && strangers.known.insert(id).inserted, strangers.refusals <= Self.refusalLimit)
        }
        if isWritten { _ = noteSignIn(of: person, .refused(.unknownPerson)) }
        guard isNew else { return }
        report(
            "somebody signed in who isn't in \"people\", or is shut out, and was refused. If they may come in, this belongs in the configuration, "
                + "with a name of your choice: \"people\": {\"name\": {\"issuer\": \(ShownText.quoted(id.issuer)), \"subject\": \(ShownText.quoted(id.subject))}}")
    }

    private func noteSignIn(of person: AuditRecord.Person, _ result: AuditRecord.Result) -> Bool {
        tasks.trySend(.record(AuditRecord(
            time: now(), agent: nil, account: nil, action: .signIn, subject: .account, result: result, person: person)))
    }

    /// Somebody lost their access. That holds already.
    func noteEnd(of people: [(AuditRecord.Person, [MessageOutbox.Dropped])]) {
        for (person, messages) in people where !messages.isEmpty { _ = tasks.trySend(.ended(person, messages)) }
        if !people.isEmpty, !tasks.trySend(.replaceKey) {
            report("the key for signing in couldn't be replaced. Remove the file \"\(SignInFile.name)\" from the dataFolder before the next start")
        }
    }

    // MARK: The task

    /// Works until ``stop()``, and then through what still waits.
    func run() async {
        while let task = await tasks.next() {
            switch task {
            // The log itself tells the owner if it doesn't work.
            case .record(let record): try? await log.record(record)
            case .ended(let person, let messages): await outbox?.record(messages, of: person)
            case .replaceKey:
                do throws(SignInFile.Problem) { try await file.replaceKey() } catch {
                    report("the key for signing in couldn't be replaced, so old cookies may work again after the next start: \(error)")
                }
            }
        }
    }

    func stop() { tasks.finish() }
}

/// Lets through a few lines in each minute, because anybody who reaches the server can cause them.
final class FewReports: Sendable {
    static let perMinute = 5

    private let state = Mutex<(minute: Int64, count: Int)>((.min, 0))
    private let now: @Sendable () -> Int64
    private let report: @Sendable (String) -> Void

    init(now: @escaping @Sendable () -> Int64, _ report: @escaping @Sendable (String) -> Void) { (self.now, self.report) = (now, report) }

    func add(_ line: String) {
        let minute = now() / 60
        let count = state.withLock { state in
            if state.minute != minute { state = (minute, 0) }
            state.count = min(state.count + 1, Self.perMinute + 1)
            return state.count
        }
        if count <= Self.perMinute { report(line) }
    }
}
