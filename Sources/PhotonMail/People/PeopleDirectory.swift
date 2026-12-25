import AuditLog
import OpenIDConnect
import Policy
import Synchronization

/// Somebody who may sign in, with what is theirs.
struct Member: Sendable, Equatable {
    let person: MailConfiguration.Person
    let accounts: [Policy.AccountName]
    let agents: [MailConfiguration.Agent]

    /// `nil` if a name is too long, which the reader of the configuration doesn't let pass.
    var auditPerson: AuditRecord.Person? { person.auditPerson }
}

extension MailConfiguration.Person {
    var auditPerson: AuditRecord.Person? { try? AuditRecord.Person(name: name, issuer: id.issuer, subject: id.subject) }
}

/// Who may use the pages for people now, and since when. A reload of the configuration changes it.
final class PeopleDirectory: Sendable {
    /// Everybody who was in the configuration since PhotonMail started. Each stays here until a restart.
    static let limit = 1024
    /// How long a question stays open, in seconds. As long as PhotonHTTP lets a sign-in take.
    static let questionLifetime: Int64 = 600

    /// One person's place in a list that only grows, so that ``accepts(_:)`` needs no lock.
    private final class Gate: Sendable {
        let id: PersonID
        /// Sessions from before this second don't count. `Int64.max` for somebody who was taken out.
        let opened: Atomic<Int64>
        let next = AtomicLazyReference<Gate>()

        init(_ id: PersonID, opened: Int64) {
            self.id = id
            self.opened = Atomic(opened)
        }
    }

    /// What came of asking for something that needs a fresh sign-in.
    enum Asked: Sendable, Equatable {
        case open(mark: String)
        /// Another question was open. Both are cancelled, and the pause begins.
        case overlap
        /// There was an overlap not long ago. It has the seconds that are left.
        case paused(Int64)
    }

    /// What somebody was sent to the provider for. Each person has at most one.
    private struct Question {
        let mark: String
        let action: OwnerAction
        let askedAt: Int64

        func isOpen(at time: Int64) -> Bool { time < askedAt.addingReportingOverflow(PeopleDirectory.questionLifetime).partialValue }
    }

    private struct State {
        var members: [PersonID: Member]
        /// When somebody was last taken out.
        var ended: [PersonID: Int64] = [:]
        var count = 0
        /// The latest time that a provider named for each person. Only of people who were in the configuration.
        var signIns: [PersonID: Int64] = [:]
        /// Only of members.
        var questions: [PersonID: Question] = [:]
        /// Until when nothing can be asked, after an overlap. It stays when somebody is taken out, so that coming back doesn't end it.
        var pauses: [PersonID: Int64] = [:]
    }

    private let first = AtomicLazyReference<Gate>()
    /// For the pages and the reload, never for ``accepts(_:)``.
    private let state: Mutex<State>

    init(_ configuration: MailConfiguration) {
        let members = Self.members(in: configuration)
        state = Mutex(State(members: members))
        for id in members.keys { open(id, from: .min) }
        state.withLock { $0.count = members.count }
    }

    /// Whether a session still counts. It is asked for every request of a browser, so it takes no lock and never waits.
    func accepts(_ session: Session) -> Bool {
        guard let gate = gate(of: PersonID(session.identity)) else { return false }
        let opened = gate.opened.load(ordering: .acquiring)
        return opened != .max && session.signedInAt >= opened
    }

    /// `nil` for everybody who may not sign in.
    func member(_ id: PersonID) -> Member? { state.withLock { $0.members[id] } }

    /// The provider says that this person signed in then, by its clock.
    func noteSignIn(of id: PersonID, at time: Int64) {
        state.withLock { state in
            guard state.members[id] != nil else { return }
            state.signIns[id] = max(time, state.signIns[id] ?? .min)
        }
    }

    /// `nil` if nothing is known since PhotonMail started.
    func lastSignIn(of id: PersonID) -> Int64? { state.withLock { $0.signIns[id] } }

    // MARK: Questions

    /// Opens a question. The same question again takes the place of the first.
    ///
    /// If one about something else is open, both are cancelled. The provider's page doesn't say what it is for, so with two of them
    /// somebody could sign in for the wrong one. Then nothing can be asked until every page of the provider from before has expired.
    /// Otherwise somebody with a copied session would only have to ask twice. Asking during the pause doesn't make it longer.
    func ask(for action: OwnerAction, by id: PersonID, at time: Int64) -> Asked {
        let mark = String(UInt64.random(in: 0 ... .max), radix: 16)
        return state.withLock { state -> Asked in
            if let end = state.pauses[id] {
                if time < end { return .paused(end - time) }
                state.pauses[id] = nil
            }
            if let open = state.questions[id], open.isOpen(at: time), open.action != action {
                state.questions[id] = nil
                state.pauses[id] = time.addingReportingOverflow(Self.questionLifetime).partialValue
                return .overlap
            }
            // Nobody can answer the question of somebody who was just taken out.
            if state.members[id] != nil { state.questions[id] = Question(mark: mark, action: action, askedAt: time) }
            return .open(mark: mark)
        }
    }

    /// Whether this question is still open. Then it is closed, so that it is answered once.
    func close(_ mark: String, for action: OwnerAction, by id: PersonID, at time: Int64) -> Bool {
        state.withLock { state in
            guard let open = state.questions[id], open.mark == mark, open.action == action else { return false }
            state.questions[id] = nil
            return open.isOpen(at: time)
        }
    }

    /// Ends the sessions of these people and lets them in no more. It holds when it returns.
    func end(_ ids: [PersonID], at time: Int64) {
        for id in ids { gate(of: id)?.opened.store(.max, ordering: .releasing) }
        state.withLock { state in
            for id in ids {
                state.members[id] = nil
                state.questions[id] = nil
                state.ended[id] = time
            }
        }
    }

    /// Whether ``use(_:at:)`` has room for the people in `configuration`.
    func hasRoom(for configuration: MailConfiguration) -> Bool {
        let new = Self.members(in: configuration).keys.filter { gate(of: $0) == nil }.count
        return state.withLock { $0.count } + new <= Self.limit
    }

    /// Lets in the people of `configuration`. Call ``end(_:at:)`` before for those who aren't there any more. Somebody
    /// who is new, or was taken out before, has to sign in after this second: an old cookie never works again.
    func use(_ configuration: MailConfiguration, at time: Int64) {
        let new = Self.members(in: configuration)
        let (old, ended) = state.withLock { ($0.members, $0.ended) }
        for id in new.keys where old[id] == nil { open(id, from: max(time, ended[id] ?? .min) + 1) }
        state.withLock { state in
            state.count += new.keys.filter { old[$0] == nil && ended[$0] == nil }.count
            state.members = new
        }
    }

    private func gate(of id: PersonID) -> Gate? {
        var next = first.load()
        while let gate = next {
            if gate.id == id { return gate }
            next = gate.next.load()
        }
        return nil
    }

    private func open(_ id: PersonID, from time: Int64) {
        if let gate = gate(of: id) { return gate.opened.store(time, ordering: .releasing) }
        let new = Gate(id, opened: time)
        var last = first.storeIfNil(new)
        while last !== new { last = last.next.storeIfNil(new) }
    }

    private static func members(in configuration: MailConfiguration) -> [PersonID: Member] {
        var members: [PersonID: Member] = [:]
        for person in configuration.people where !person.isRevoked {
            members[person.id] = Member(
                person: person, accounts: configuration.accounts.filter { $0.person == person.name }.map(\.name),
                agents: configuration.agents.filter { configuration.person(of: $0)?.name == person.name })
        }
        return members
    }
}

extension PersonID {
    init(_ identity: Identity) { self.init(issuer: identity.issuer, subject: identity.subject) }
}
