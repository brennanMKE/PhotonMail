package import AuditLog
import HTTPCore
package import IMAP
package import MailCore
package import Policy

/// How much one command reads and gives. Every reply stays below ``HandOffLimits/replyBytes``.
package struct ReadingLimits: Sendable {
    /// After this many messages a search stops and gives a mark, however few of them the role can see.
    ///
    /// It goes on to the next lower multiple of this number, and the mark is that multiple. So a search
    /// looks at about twice as many at most, and the mark names no message.
    package var examinedMessages = 1000
    /// Most bytes of text from one message.
    package var textBytes = 256 * 1024
    /// Largest attachment, in its encoded form and as a file. The whole file is held in memory with the
    /// result.
    package var attachmentBytes = 1_000_000
    package var folders = 1000
    package var folderBytes = 512 * 1024
    /// Most people shown for each field of a message in a list, and of a single message.
    package var peopleInList = 5
    package var people = 100

    /// Also for the date.
    static let subjectBytes = 1000
    static let nameBytes = 200
    static let typeBytes = 127
    static let attachments = 100
    /// Overviews fetched at once, which can take 64 KB each.
    static let overviews = 50

    package init() {}
}

/// Reads and changes one account's mail for agents, each within its role. One worker does both, so commands
/// stay in order. `Changes.swift` has the part about changes, and `Submitting.swift` the one about sending.
///
/// For every read, in this order:
///
/// 1. Find the agent's role, as it is now.
/// 2. Refuse what can be refused without the mailbox.
/// 3. Look at the message's header and decide. Only then fetch its text or attachment, and decide again
///    with what came back.
/// 4. Write one record in the audit log, with the real reason. It says `allowed` for what the agent is
///    about to be given.
/// 5. Answer. If the record couldn't be written, the answer is a general error.
///
/// `Mailbox.run()` and `AuditLog.run()` must be running, and the log must stop last.
package struct ReadingWorker<Connector: MailConnector, C: Clock>: MailWorker where C.Duration == Duration {
    package typealias MailClient = Client<Connector.Transport, C>

    let account: Policy.AccountName
    let sender: OutgoingMailbox
    let mailbox: IMAP.Mailbox<Connector, C>
    /// `nil` if the account can't send.
    let sending: SendingDesk?
    /// `nil` if folders can't be watched.
    let watching: WatchDesk?
    private let log: AuditLog
    private let limits: ReadingLimits
    let now: @Sendable () -> Int64
    let role: @Sendable (Agent) -> Role?

    /// - Parameters:
    ///   - sender: who drafts and messages are from. Agents can't choose it.
    ///   - sending: the same one for all accounts, or `nil` if this account can't send.
    ///   - watching: for this account alone, and it must be running.
    ///   - now: seconds since 1970.
    ///   - role: the agent's role for this account, or `nil` if it has none or its token was revoked. Asked
    ///     for each command, so it may change.
    package init(
        account: Policy.AccountName, sender: OutgoingMailbox, mailbox: IMAP.Mailbox<Connector, C>, sending: SendingDesk? = nil,
        watching: WatchDesk? = nil, log: AuditLog, limits: ReadingLimits = ReadingLimits(), now: @escaping @Sendable () -> Int64, role: @escaping @Sendable (Agent) -> Role?
    ) {
        precondition(limits.examinedMessages > 0 && limits.examinedMessages <= Int(UInt32.max))
        self.account = account
        self.sender = sender
        self.mailbox = mailbox
        self.sending = sending
        self.watching = watching
        self.log = log
        self.limits = limits
        self.now = now
        self.role = role
    }

    package func perform(_ command: ReadingCommand, as id: OperationID, for agent: Agent) async throws(MailWorkError) -> ReadingReply {
        switch command {
        case .change(let request): return .changed(try await change(request, for: agent))
        case .submit(let request): return .submission(try await submit(request, as: id, for: agent))
        case .submissions(let id): return .submissions(try submissions(id, of: agent))
        case .cancelSubmission(let id): return .submission(try await cancelSubmission(id, for: agent))
        case .watch(let folders): return .watching(try await watch(folders, for: agent))
        case .folders, .search, .header, .text, .attachments, .attachment: break
        }
        let role = role(agent)
        let outcome: Result<ReadingReply, ReadingProblem>
        do {
            guard let role else { throw Refusal.otherAccount }
            outcome = .success(try await carryOut(command, MessageView(role: role, account: account, now: now())))
        } catch {
            outcome = .failure(ReadingProblem(error))
        }
        do {
            try await record(command, outcome, of: agent.id)
        } catch {
            // Not even a refusal is passed on.
            throw ReadingProblem(result: .unknown, answer: .internalError).workError(for: role)
        }
        switch outcome {
        case .success(let reply): return reply
        case .failure(let problem): throw problem.workError(for: role)
        }
    }

    package func listening(_ isListening: Bool, _ agent: Agent) { watching?.listening(isListening, agent) }
    package func accessChanged() { watching?.accessChanged() }

    private func record(_ command: ReadingCommand, _ outcome: Result<ReadingReply, ReadingProblem>, of agent: AgentID) async throws(AuditLogError) {
        let (action, subject): (AuditRecord.Action, AuditRecord.Subject) = switch command {
        case .folders: (.folders, .account)
        // One record. The messages outside the role were not asked for one by one, and thousands of
        // records would hide the others.
        case .search(let request): (.search, .folder(try FolderNames.forLog(request.folder)))
        case .header(let reference): (.headers, try Self.subject(reference))
        case .text(let reference): (.read, try Self.subject(reference))
        case .attachments(let reference), .attachment(_, let reference): (.attachments, try Self.subject(reference))
        case .change, .submit, .submissions, .cancelSubmission, .watch: preconditionFailure("only reads get here")
        }
        let result: AuditRecord.Result = switch outcome {
        case .success: .allowed
        case .failure(let problem): problem.result
        }
        try await record(action, subject, result, of: agent)
    }

    func record(
        _ action: AuditRecord.Action, _ subject: AuditRecord.Subject, _ result: AuditRecord.Result, of agent: AgentID
    ) async throws(AuditLogError) {
        try await log.record(AuditRecord(
            time: now(), agent: try .init(agent.name), account: try .init(account.description), action: action, subject: subject,
            result: result))
    }

    static func subject(_ reference: MailReference) throws(AuditLogError) -> AuditRecord.Subject {
        .message(try FolderNames.forLog(reference.folder), uidValidity: reference.uidValidity, uid: reference.uid)
    }

    // MARK: Commands

    /// Throws a ``Refusal``, a ``ReadingProblem`` or an error of the mailbox.
    private func carryOut(_ command: ReadingCommand, _ view: MessageView) async throws -> ReadingReply {
        switch command {
        case .change, .submit, .submissions, .cancelSubmission, .watch: preconditionFailure("only reads get here")
        case .folders: return .folders(try await folders(view))
        case .search(let request): return .search(try await search(request, view))
        case .header(let reference):
            let folder = try possible(.headers, reference, view)
            return try await mailbox.use { [limits] client in
                let overview = try await Self.find(reference, folder, for: .headers, client, view)
                return .header(MessageHeader(overview, in: reference.folder, people: limits.people))
            }
        case .text(let reference):
            let folder = try possible(.read, reference, view)
            return try await mailbox.use { [limits] client in
                let overview = try await Self.find(reference, folder, for: .read, client, view)
                let message = try await client.text(of: overview.reference, limit: limits.textBytes)
                try view.require(.read, message.overview, in: reference.folder)
                return .text(MessageBody(message, reference, showsAttachments: view.role.actions.contains(.attachments)))
            }
        case .attachments(let reference):
            let folder = try possible(.attachments, reference, view)
            return try await mailbox.use { client in
                let overview = try await Self.find(reference, folder, for: .attachments, client, view)
                let found = try await client.attachments(of: overview.reference)
                try view.require(.attachments, found.overview, in: reference.folder)
                return .attachments(AttachmentList(found.attachments, reference))
            }
        case .attachment(let number, let reference):
            let folder = try possible(.attachments, reference, view)
            guard (try? SectionName.part(number)) != nil else { throw Refusal.notFound }
            return try await mailbox.use { [limits] client in
                let overview = try await Self.find(reference, folder, for: .attachments, client, view)
                var info: AttachmentInfo?
                var content = ByteBuffer()
                let isDamaged = try await client.attachment(number, in: overview.reference, limit: limits.attachmentBytes) { overview, found in
                    try view.require(.attachments, overview, in: reference.folder)
                    info = found
                } receive: {
                    // The client holds the server to the limit, and decoding doesn't make it longer.
                    content.append($0)
                }
                guard let info else { throw ReadingError.notFound }
                return .attachment(AttachmentContent(
                    reference: reference, attachment: AttachmentEntry(info), content: Untrusted(content), isDamaged: isDamaged))
            }
        }
    }

    /// Checks what can be checked without the mailbox, and returns the folder to open.
    func possible(_ request: MessageRequest, _ reference: MailReference, _ view: MessageView) throws(Refusal) -> IMAP.FolderName {
        try view.requirePossible(request, in: reference.folder)
        guard reference.uid > 0, let folder = FolderNames.forMailbox(reference.folder) else { throw .notFound }
        return folder
    }

    /// The header of a message that the role may do `request` with.
    ///
    /// This is a round trip of its own. A hidden message then takes as long as one that doesn't exist, no
    /// matter how large it is, and what goes wrong later is about a message that the agent may know of.
    nonisolated(nonsending) static func find(
        _ reference: MailReference, _ folder: IMAP.FolderName, for request: MessageRequest, _ client: MailClient, _ view: MessageView
    ) async throws -> MessageOverview {
        let found: MessageOverview?
        do {
            found = try await client.overviews(of: [reference.uid], in: folder, uidValidity: reference.uidValidity).first
        } catch let error as ReadingError {
            // The folder is one that the role can see, so what goes wrong with it can be told. Once it is
            // open, the trouble is with the message.
            guard case .open = client.session.state, error != .folderRebuilt else { throw error }
            throw ReadingProblem(error as any Error).hidden
        }
        try view.require(request, found, in: reference.folder)
        // `require` refuses a message that wasn't found.
        guard let found else { throw Refusal.notFound }
        return found
    }

    private func folders(_ view: MessageView) async throws -> FolderList {
        guard view.role.actions.contains(.headers) else { throw Refusal.actionNotGranted(.headers) }
        guard view.role.account == account else { throw Refusal.otherAccount }
        let all = try await mailbox.use { try await $0.folders() }.compactMap(FolderEntry.init)
        let visible = Set(view.role.visibleFolders(all.map(\.name), in: account))
        let entries = all.filter { visible.contains($0.name) }
        var bytes = 0
        let shown = entries.prefix(limits.folders).prefix { entry in
            bytes += entry.byteCount
            return bytes <= limits.folderBytes
        }
        return FolderList(folders: Array(shown), omitted: entries.count - shown.count)
    }

    private func search(_ request: SearchRequest, _ view: MessageView) async throws -> SearchResults {
        if case .refused(let refusal) = view.role.decideSearch(of: request.fields, in: request.folder, account: account) { throw refusal }
        guard let folder = FolderNames.forMailbox(request.folder) else { throw Refusal.notFound }
        return try await mailbox.use { [limits] in try await Self.search(request, in: folder, $0, view, limits) }
    }

    /// Looks at messages from the newest on, until the page is full, there are no more, or it has looked at
    /// enough.
    private nonisolated(nonsending) static func search(
        _ request: SearchRequest, in folder: IMAP.FolderName, _ client: MailClient, _ view: MessageView, _ limits: ReadingLimits
    ) async throws -> SearchResults {
        let keys = request.keys + (view.ageKey.map { [$0] } ?? [])
        var messages: [MessageHeader] = []
        var before = request.mark?.before
        var examined = 0
        /// Set once enough messages were looked at: those with a lower UID are left for the next page.
        var end: UInt32?

        while true {
            let found = try await client.search(keys, in: folder, limit: MailClient.pageLimit, before: before)
            func mark(_ uid: UInt32) -> SearchMark { SearchMark(uidValidity: found.uidValidity, before: uid) }
            if let mark = request.mark, mark.uidValidity != found.uidValidity { throw ReadingError.folderRebuilt }

            var uids = found.uids[...]
            while !uids.isEmpty {
                let piece = uids.prefix(ReadingLimits.overviews).prefix { $0 >= end ?? 0 }
                if piece.isEmpty { break }
                uids = uids.dropFirst(piece.count)
                let overviews = try await client.overviews(of: Array(piece), in: folder, uidValidity: found.uidValidity)
                let visible = view.role.visible(overviews, now: view.now) { view.facts(of: $0, in: request.folder) }
                for overview in visible {
                    messages.append(MessageHeader(overview, in: request.folder, people: limits.peopleInList))
                    // Always with a mark. Leaving it out when nothing follows would tell the agent, the
                    // rest of the time, that there is mail it can't see.
                    if messages.count == request.limit { return SearchResults(messages: messages, next: mark(overview.reference.uid)) }
                }
                examined += piece.count
                if end == nil, examined >= limits.examinedMessages, let last = piece.last {
                    end = last - last % UInt32(limits.examinedMessages)
                }
            }
            if uids.isEmpty, found.hasMore, let last = found.uids.last {
                before = last
                continue
            }
            // For the same reason, a search that reached the limit doesn't say whether anything follows.
            return SearchResults(messages: messages, next: end.flatMap { $0 > 0 ? mark($0) : nil })
        }
    }
}
