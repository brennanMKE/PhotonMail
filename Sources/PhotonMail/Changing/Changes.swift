import AuditLog
import HTTPCore
import IMAP
import MailCore
import MailTransport
import Policy

/// Changing mail. For every change, in this order:
///
/// 1. Find the agent's role, as it is now, and refuse what can be refused without the mailbox.
/// 2. In one piece of work on the mailbox: look at the message's header, decide, write the record
///    `allowed`, and only then make the change. Without that record nothing is changed.
/// 3. Write a second record with the outcome: `done`, `failed`, or `unknown` if it is uncertain. A refusal
///    is one record.
/// 4. Answer. A change is made at most once, whatever happens.
///
/// If only the second record can't be written, the agent still gets the true answer, because the change was
/// made or may have been. The log then has `allowed` with no outcome after it, which means `unknown`.
extension ReadingWorker {
    func change(_ request: ChangeRequest, for agent: Agent) async throws(MailWorkError) -> ChangeReport {
        let role = role(agent)
        let result: ChangeResult
        do {
            guard let role else { throw Refusal.otherAccount }
            result = try await carryOut(request, MessageView(role: role, account: account, now: now())) {
                do { try await record(request, .allowed, of: agent.id) } catch { throw ReadingProblem.noRecord }
            }
        } catch {
            // Whatever it was, it came before the change.
            let problem = ReadingProblem(error)
            do {
                try await record(request, problem.result, of: agent.id)
            } catch {
                // Not even a refusal is passed on.
                throw ReadingProblem.noRecord.changeError(for: role)
            }
            throw problem.changeError(for: role)
        }

        switch result {
        case .done(let place):
            try? await record(request, .done, of: agent.id)
            return report(request, place, role)
        case .notDone(let failure):
            let problem = ReadingProblem(failure.reason)
            try? await record(request, problem.result, of: agent.id)
            throw problem.changeError(for: role)
        case .uncertain:
            try? await record(request, .unknown, of: agent.id)
            throw .uncertain(ReadingProblem.uncertain)
        }
    }

    private func record(_ request: ChangeRequest, _ result: AuditRecord.Result, of agent: AgentID) async throws(AuditLogError) {
        switch request {
        case .setFlag(_, _, let reference): try await record(.label, try Self.subject(reference), result, of: agent)
        case .move(let reference, let folder):
            try await record(.move(to: try FolderNames.forLog(folder)), try Self.subject(reference), result, of: agent)
        case .trash(let reference): try await record(.trash, try Self.subject(reference), result, of: agent)
        case .draft: try await record(.draft, .account, result, of: agent)
        }
    }

    private func report(_ request: ChangeRequest, _ place: MessageReference?, _ role: Role?) -> ChangeReport {
        /// The names of the folders for Trash and drafts aren't told to a role that can't see them.
        func visible(_ place: MessageReference?) -> MailReference? {
            guard let place, let folder = FolderNames.forPolicy(place.folder), let role, role.names(folder) else { return nil }
            return MailReference(folder: folder, uidValidity: place.uidValidity, uid: place.uid)
        }
        return switch request {
        case .setFlag(_, _, let reference): ChangeReport(kind: .flag, message: reference)
        case .move: ChangeReport(kind: .move, message: visible(place))
        case .trash: ChangeReport(kind: .trash, message: visible(place))
        case .draft: ChangeReport(kind: .draft, message: visible(place))
        }
    }

    // MARK: Steps

    /// If it throws, nothing was changed: `Mailbox.change` runs its work once, and here nothing in it can throw
    /// after the change has begun.
    ///
    /// - Parameter recordAllowed: throws if there is no record. Called just before the change.
    private func carryOut(
        _ request: ChangeRequest, _ view: MessageView, recordAllowed: @escaping @Sendable () async throws -> Void
    ) async throws -> ChangeResult {
        switch request {
        case .setFlag(let flag, let isSet, let reference):
            let folder = try possible(.label, reference, view)
            return try await mailbox.change { changer in
                let overview = try await Self.find(reference, folder, for: .label, changer.reader, view)
                try await recordAllowed()
                return await changer.setFlag(flag, isSet, on: overview.reference)
            }
        case .move(let reference, let name):
            // Decided a first time as if the folder were an ordinary one, because its kind is asked for only
            // if the role can see the message. So a hidden message takes as long as a missing one.
            let request = MessageRequest.move(to: name, kind: .ordinary)
            let folder = try possible(request, reference, view)
            guard let destination = FolderNames.forMailbox(name) else { throw Refusal.destinationUnknown }
            return try await mailbox.change { changer in
                let overview = try await Self.find(reference, folder, for: request, changer.reader, view)
                let kind = FolderKind(of: destination, in: try await changer.reader.folders())
                try view.require(.move(to: name, kind: kind), overview, in: reference.folder)
                try await recordAllowed()
                return await changer.move(overview.reference, to: destination)
            }
        case .trash(let reference):
            let folder = try possible(.trash, reference, view)
            return try await mailbox.change { changer in
                let overview = try await Self.find(reference, folder, for: .trash, changer.reader, view)
                try await recordAllowed()
                return await changer.moveToTrash(overview.reference)
            }
        case .draft(let draft):
            if case .refused(let refusal) = view.role.decideDraft(.new, in: account, now: view.now) { throw refusal }
            var writer = try draft.writer(from: sender, now: view.now)
            let message = DraftMessage(writer)
            var content = ByteBuffer(capacity: writer.size)
            _ = try writer.start(into: &content)
            return try await mailbox.change { [content] changer in
                try await recordAllowed()
                var rest: ByteBuffer? = content
                return await changer.saveDraft(message) {
                    defer { rest = nil }
                    return rest
                }
            }
        }
    }
}

extension FolderKind {
    /// From the server's list. If that marks no folder as Trash, any of them could be it.
    init(of name: IMAP.FolderName, in folders: [FolderInfo]) {
        guard let folder = folders.first(where: { $0.name == name }), folders.contains(where: { $0.use == .trash }) else {
            self = .unknown
            return
        }
        self = folder.use == .trash || folder.use == .junk ? .trash : .ordinary
    }
}

extension Role {
    /// Whether the agent may hear of this folder.
    fileprivate func names(_ folder: Policy.FolderName) -> Bool {
        switch folders {
        case .any: true
        case .only(let names): names.contains(folder)
        }
    }
}

// MARK: Problems

extension ReadingProblem {
    /// The change wasn't started, because there would have been no record of it.
    static let noRecord = ReadingProblem(result: .failed(.cancelled), answer: .internalError)

    static let uncertain = "It isn't certain whether this was done, because the mail server didn't confirm it. Don't repeat it. "
        + "Tell the user, who can look in the mailbox."

    /// Why `Changer` changed nothing. The role could see the message, so the agent may know the reason.
    init(_ reason: ChangeResult.Reason) {
        func problem(_ reason: AuditRecord.Reason, _ text: String) -> ReadingProblem { .init(result: .failed(reason), answer: .notChanged(text)) }
        self = switch reason {
        // It was there a moment ago.
        case .notFound: .init(result: .failed(.notFound), answer: .refused(.notFound))
        case .folderNotFound: .init(result: .failed(.notFound), answer: .refused(.notFound))
        case .folderRebuilt: .init(ReadingError.folderRebuilt as any Error)
        case .readOnly: problem(.mailServerRefused, "The mail server doesn't let this folder be changed.")
        case .sameFolder: problem(.destinationNotAllowed, "The message is in that folder already.")
        case .folderIsEmptied: problem(.destinationNotAllowed, "That folder is for deleted mail or spam. To delete a message, use trash_message.")
        case .unknownFolder(.trash): problem(.destinationUnknown, "The mail server doesn't say which folder is Trash.")
        case .unknownFolder: problem(.destinationUnknown, "The mail server doesn't say which folder is for drafts.")
        case .cannotMove: problem(.mailServerRefused, "This mail server has no safe way to move mail.")
        case .flagNotKept: problem(.mailServerRefused, "This folder doesn't keep this flag.")
        case .tooLarge: problem(.tooLarge, "The draft is larger than the mail server takes.")
        // The writer's messages are none of these, unless the account's address isn't ASCII.
        case .notASCII, .draftUnavailable, .badDraft: .init(result: .failed(.unreadable), answer: .internalError)
        case .refused: .init(result: .failed(.mailServerRefused), answer: .mailServerRefused)
        case .noEffect: problem(.mailServerRefused, "The mail server accepted this and did nothing.")
        case .interrupted(let error): .init(error as any Error)
        case .busy: .init(result: .failed(.mailServerUnavailable), answer: .mailServerUnavailable)
        }
    }

    /// The same as ``workError(for:)`` for a change that wasn't made.
    func changeError(for role: Role?) -> MailWorkError {
        switch workError(for: role) {
        case .failed(let text): .notDone(text + " Nothing was changed.")
        case let error: error
        }
    }
}
