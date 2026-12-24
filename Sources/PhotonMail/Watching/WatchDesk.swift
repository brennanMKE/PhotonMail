import AuditLog
import HTTPCore
import IMAP
package import Policy
import Synchronization

/// What an agent hears about a folder that it watches. It holds nothing from the text of mail, and only messages
/// that its role could see at that moment.
package enum WatchNews: Sendable, Equatable {
    package enum End: String, Sendable, Equatable {
        /// The role doesn't include the folder any more.
        case notAllowed = "not_allowed"
        /// The mail server doesn't open the folder.
        case notFound = "not_found"
        /// Something here is broken, such as the audit log.
        case unavailable
    }

    /// The agent hears about everything that arrives from now on.
    case started(Policy.FolderName)
    /// Newest first. `omitted` counts more messages that the role can see.
    case newMail(Policy.FolderName, [MailReference], omitted: Int)
    /// What came can't be known, because the server rebuilt the folder.
    case searchAgain(Policy.FolderName)
    case ended(Policy.FolderName, End)

    var byteCount: Int {
        switch self {
        case .started(let folder), .searchAgain(let folder), .ended(let folder, _): folder.description.utf8.count + 16
        case .newMail(let folder, let messages, _): messages.reduce(folder.description.utf8.count + 16) { $0 + $1.byteCount }
        }
    }
}

/// Who watches which folder of one account, and the connections for that. docs/WATCHING.md describes it.
///
/// There is one connection for each watched folder, however many agents watch it, and none if nobody does. A
/// watch belongs to an agent's token, and ends with the last event stream that uses it.
///
/// What is known about the agents is behind a short lock, which is never held while waiting or while a role
/// is looked up. Everything else belongs to ``run(_:settings:tell:)``.
package final class WatchDesk: Sendable {
    /// Also the most that one command can name.
    static let foldersPerAgent = 3
    /// Each needs a connection. Gmail allows 15 email clients for an account, and a person's own phone and
    /// mail program share that. One more is for commands.
    static let foldersPerAccount = 5
    static let messagesPerEvent = 20

    enum Problem: Error, Equatable {
        case noStream
        case tooManyFolders
    }

    private struct Watch: Hashable {
        let agent: Agent
        let folder: Policy.FolderName
    }

    private struct State {
        /// Tokens with an open event stream.
        var listeners: Set<Agent> = []
        var watches: Set<Watch> = []
        /// The connection that serves a folder's watches. One that isn't here is stopped, also if the folder is watched
        /// again since then: the new watches need a new beginning.
        var current: [Policy.FolderName: Int] = [:]
        /// Folders whose connection has begun to watch.
        var started: Set<Policy.FolderName> = []
        /// To be told that they began.
        var greetings: [Watch] = []
        /// To be written down, and told if there is a reason. They stay few, because watches begin only after they
        /// were written.
        var endings: [(watch: Watch, result: AuditRecord.Result, reason: WatchNews.End?)] = []

        mutating func end(_ watch: Watch, _ result: AuditRecord.Result, _ reason: WatchNews.End? = nil) {
            guard watches.remove(watch) != nil else { return }
            endings.append((watch, result, reason))
            greetings.removeAll { $0 == watch }
            if !watches.contains(where: { $0.folder == watch.folder }) {
                current[watch.folder] = nil
                started.remove(watch.folder)
            }
        }
    }

    private let account: Policy.AccountName
    private let log: AuditLog
    private let now: @Sendable () -> Int64
    private let isValid: @Sendable (Agent) -> Bool
    private let role: @Sendable (Agent) -> Role?
    private let state = Mutex(State())
    /// Wakes ``run(_:settings:tell:)``. One is enough for any number of changes.
    private let changed = BoundedAsyncQueue<Void>(capacity: 1)

    /// - Parameters:
    ///   - isValid: whether the agent's token still is. Only for the log.
    ///   - role: as for ``ReadingWorker``.
    init(
        account: Policy.AccountName, log: AuditLog, now: @escaping @Sendable () -> Int64, isValid: @escaping @Sendable (Agent) -> Bool,
        role: @escaping @Sendable (Agent) -> Role?
    ) {
        (self.account, self.log, self.now, self.isValid, self.role) = (account, log, now, isValid, role)
    }

    // MARK: Called by the account's task

    func listening(_ isListening: Bool, _ agent: Agent) {
        state.withLock { state in
            if isListening {
                state.listeners.insert(agent)
            } else {
                state.listeners.remove(agent)
                for watch in state.watches where watch.agent == agent { state.end(watch, .done) }
            }
        }
        _ = changed.trySend(())
    }

    /// Ends each watch that the role doesn't allow any more.
    func accessChanged() {
        for watch in state.withLock({ $0.watches }) {
            guard let refusal = refusal(of: watch.folder, role(watch.agent)) else { continue }
            // Its stream says that the token isn't valid any more.
            if isValid(watch.agent) {
                state.withLock { $0.end(watch, .refused(.init(refusing: refusal)), .notAllowed) }
            } else {
                state.withLock { $0.end(watch, .refused(.tokenRevoked)) }
            }
        }
        _ = changed.trySend(())
    }

    // MARK: Called by the worker, one at a time

    /// Whether the role may watch `folder`: the same as for a search of all its mail.
    func refusal(of folder: Policy.FolderName, _ role: Role?) -> Refusal? {
        guard let role else { return .otherAccount }
        if case .refused(let refusal) = role.decideSearch(of: [], in: folder, account: account) { return refusal }
        return FolderNames.forMailbox(folder) == nil ? .notFound : nil
    }

    /// Whether `agent` can watch exactly `folders`, and which of them it doesn't watch yet.
    func check(_ folders: [Policy.FolderName], for agent: Agent) throws(Problem) -> [Policy.FolderName] {
        let result = state.withLock { state in Self.check(folders, for: agent, state) }
        return try result.get()
    }

    private static func check(_ folders: [Policy.FolderName], for agent: Agent, _ state: State) -> Result<[Policy.FolderName], Problem> {
        guard folders.isEmpty || state.listeners.contains(agent) else { return .failure(.noStream) }
        let others = state.watches.filter { $0.agent != agent }
        let ownOthers = others.filter { $0.agent.id == agent.id }
        guard Set(ownOthers.map(\.folder)).union(folders).count <= foldersPerAgent, Set(others.map(\.folder)).union(folders).count <= foldersPerAccount
        else { return .failure(.tooManyFolders) }
        return .success(folders.filter { !state.watches.contains(Watch(agent: agent, folder: $0)) })
    }

    /// Makes `folders` the ones that `agent` watches.
    func set(_ folders: [Policy.FolderName], for agent: Agent) throws(Problem) {
        let result = state.withLock { state in
            let result = Self.check(folders, for: agent, state)
            guard case .success(let new) = result else { return result }
            for watch in state.watches where watch.agent == agent && !folders.contains(watch.folder) { state.end(watch, .done) }
            for folder in new {
                let watch = Watch(agent: agent, folder: folder)
                state.watches.insert(watch)
                if state.started.contains(folder) { state.greetings.append(watch) }
            }
            return result
        }
        _ = changed.trySend(())
        _ = try result.get()
    }

    // MARK: Running

    private enum Step: Sendable {
        case changed
        case stopped(Policy.FolderName, number: Int, isRefused: Bool)
    }

    /// Holds the connections until the task is cancelled. Call it once.
    ///
    /// - Parameter tell: sends news to the open streams with the agent's token.
    func run<Connector: MailConnector, C: Clock>(
        _ mailbox: IMAP.Mailbox<Connector, C>, settings: WatchSettings, tell: @escaping @Sendable (WatchNews, Agent) async -> Void
    ) async where C.Duration == Duration {
        await withTaskGroup(of: Step.self) { group in
            var running: [Policy.FolderName: (number: Int, stop: BoundedAsyncQueue<Void>)] = [:]
            var lastNumber = 0
            group.addTask { [changed] in
                _ = await changed.next()
                return .changed
            }
            while let step = await group.next(), !Task.isCancelled {
                switch step {
                case .changed:
                    group.addTask { [changed] in
                        _ = await changed.next()
                        return .changed
                    }
                case .stopped(let folder, let number, let isRefused):
                    running[folder] = nil
                    if isRefused {
                        state.withLock { state in
                            guard state.current[folder] == number else { return }
                            for watch in state.watches where watch.folder == folder { state.end(watch, .failed(.notFound), .notFound) }
                        }
                    }
                }

                let (watched, current) = state.withLock { state in (Set(state.watches.map(\.folder)), state.current) }
                for (folder, connection) in running where current[folder] != connection.number { connection.stop.finish() }
                // One that is stopping counts, so there are never more connections than allowed.
                for folder in watched where running[folder] == nil && running.count < Self.foldersPerAccount {
                    guard let name = FolderNames.forMailbox(folder) else { continue }
                    lastNumber += 1
                    let number = lastNumber
                    // Unless everybody left since then.
                    let isWanted = state.withLock { state in
                        guard state.watches.contains(where: { $0.folder == folder }) else { return false }
                        state.current[folder] = number
                        return true
                    }
                    guard isWanted else { continue }
                    let stop = BoundedAsyncQueue<Void>(capacity: 1)
                    running[folder] = (number, stop)
                    group.addTask {
                        let isOpened = await Self.until(stop) {
                            await mailbox.watch(name, settings: settings) { await self.receive($0, of: folder, from: number, tell) }
                        }
                        return .stopped(folder, number: number, isRefused: !isOpened)
                    }
                }
                await catchUp(tell)
            }
            group.cancelAll()
        }
        // The streams are gone, so nobody is told. The log still runs.
        state.withLock { state in for watch in state.watches { state.end(watch, .done) } }
        await catchUp { _, _ in }
    }

    /// Runs `body` until `stop` is finished.
    private static func until(_ stop: BoundedAsyncQueue<Void>, _ body: @escaping @Sendable () async -> Bool) async -> Bool {
        await withTaskGroup(of: Bool?.self) { group in
            group.addTask { await body() }
            group.addTask {
                _ = await stop.next()
                return nil
            }
            var result = await group.next() ?? nil
            group.cancelAll()
            while let next = await group.next() { result = result ?? next }
            return result ?? true
        }
    }

    /// Writes down what ended, and tells what the agents don't know yet.
    private func catchUp(_ tell: @Sendable (WatchNews, Agent) async -> Void) async {
        let (endings, greetings) = state.withLock { state in
            defer { (state.endings, state.greetings) = ([], []) }
            return (state.endings, state.greetings)
        }
        for (watch, result, reason) in endings {
            // It has ended, whether or not that can be written.
            try? await record(.watch, watch, result)
            if let reason { await tell(.ended(watch.folder, reason), watch.agent) }
        }
        for watch in greetings { await tell(.started(watch.folder), watch.agent) }
    }

    private func record(_ action: AuditRecord.Action, _ watch: Watch, _ result: AuditRecord.Result) async throws(AuditLogError) {
        try await log.record(AuditRecord(
            time: now(), agent: try .init(watch.agent.id.name), account: try .init(account.description), action: action,
            subject: .folder(try FolderNames.forLog(watch.folder)), result: result))
    }

    // MARK: News

    /// - Parameter number: the connection's.
    private func receive(
        _ news: FolderNews, of folder: Policy.FolderName, from number: Int, _ tell: @Sendable (WatchNews, Agent) async -> Void
    ) async {
        let watches = state.withLock { state -> [Watch] in
            guard state.current[folder] == number else { return [] }
            if case .started = news { state.started.insert(folder) }
            return state.watches.filter { $0.folder == folder }
        }
        for watch in watches {
            switch news {
            case .started: await tell(.started(folder), watch.agent)
            case .rebuilt: await tell(.searchAgain(folder), watch.agent)
            case .arrived(let overviews): await announce(overviews, to: watch, tell)
            }
        }
    }

    /// Tells `watch` about those of `overviews` that its role can see, if there are any. If not, nothing happens at
    /// all.
    private func announce(_ overviews: [MessageOverview], to watch: Watch, _ tell: @Sendable (WatchNews, Agent) async -> Void) async {
        guard !visible(overviews, to: watch).isEmpty else { return }
        do {
            try await record(.notify, watch, .allowed)
        } catch {
            // Without a record it can't be told, and the agent mustn't believe that nothing came.
            state.withLock { $0.end(watch, .failed(.cancelled), .unavailable) }
            _ = changed.trySend(())
            return
        }
        // Again, because the role may have changed while that was written, or the watch ended.
        let messages = visible(overviews, to: watch)
        guard !messages.isEmpty, state.withLock({ $0.watches.contains(watch) }) else { return }
        let references = messages.reversed().prefix(Self.messagesPerEvent).map {
            MailReference(folder: watch.folder, uidValidity: $0.reference.uidValidity, uid: $0.reference.uid)
        }
        await tell(.newMail(watch.folder, references, omitted: messages.count - references.count), watch.agent)
    }

    /// The same rules as for the results of a search, with the role as it is now.
    private func visible(_ overviews: [MessageOverview], to watch: Watch) -> [MessageOverview] {
        guard let role = role(watch.agent), refusal(of: watch.folder, role) == nil else { return [] }
        let view = MessageView(role: role, account: account, now: now())
        return role.visible(overviews, now: view.now) { view.facts(of: $0, in: watch.folder) }
    }
}

extension ReadingWorker {
    /// Makes `folders` the ones that the agent watches, or refuses all of them. A folder that begins to be watched, or
    /// is refused, gets a record.
    func watch(_ folders: [Policy.FolderName], for agent: Agent) async throws(MailWorkError) -> [Policy.FolderName] {
        guard let watching else { throw .refused("This account can't be watched.") }
        let role = role(agent)
        func write(_ folder: Policy.FolderName, _ result: AuditRecord.Result) async throws(MailWorkError) {
            do { try await record(.watch, .folder(try FolderNames.forLog(folder)), result, of: agent.id) } catch {
                throw ReadingProblem(result: .unknown, answer: .internalError).workError(for: role)
            }
        }
        for folder in folders {
            guard let refusal = watching.refusal(of: folder, role) else { continue }
            let problem = ReadingProblem(refusal)
            try await write(folder, problem.result)
            throw problem.workError(for: role)
        }
        do {
            for folder in try watching.check(folders, for: agent) { try await write(folder, .allowed) }
            // The stream may have ended meanwhile.
            try watching.set(folders, for: agent)
            // The role too. Nothing would be told, but nobody would end the watch.
            watching.accessChanged()
        } catch let problem as WatchDesk.Problem {
            if let folder = folders.first { try await write(folder, .refused(problem == .noStream ? .cancelled : .tooManyFolders)) }
            switch problem {
            case .noStream: throw .refused("Open the event stream of this account first, with the same token, and wait for its event opened.")
            case .tooManyFolders:
                throw .refused("PhotonMail can't watch these folders too. Watch fewer, or search from time to time instead.")
            }
        } catch let error as MailWorkError {
            throw error
        } catch {
            throw .failed("PhotonMail can't do this now.")
        }
        return folders
    }
}
