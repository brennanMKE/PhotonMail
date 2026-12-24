import AuditLog
import HTTPCore
import MailCore
import Outbox
import Policy

/// What an account's worker needs for sending. There is one for the whole service.
package struct SendingDesk: Sendable {
    let outbox: MessageOutbox
    let submissions: Submissions
}

/// Taking messages for the outbox. For every one, in this order:
///
/// 1. Find the agent's role, as it is now, and refuse what can be refused at once.
/// 2. If the same command came before, answer with what became of that message.
/// 3. For a reply, look up the message that it answers, which the role must be able to read. Its thread and its
///    people come from there, never from the agent.
/// 4. Hand it to the outbox, which decides, writes the audit record and keeps the message.
///
/// Nothing here sends anything: `Sender` does that.
///
/// Asking for the state of a message has no audit record, because it only tells the agent about itself. Neither
/// has cancelling one that isn't there or has ended.
extension ReadingWorker {
    func submit(_ request: SubmissionRequest, as id: OperationID, for agent: Agent) async throws(MailWorkError) -> SubmissionReport {
        let role = role(agent)
        do {
            guard let role else { throw Refusal.otherAccount }
            guard role.actions.contains(.send) else { throw Refusal.actionNotGranted(.send) }
            guard let sending else { throw ReadingProblem.cannotSend }
            let seconds = now()
            switch sending.submissions.start(id, of: agent.id, in: account, request.fingerprint, at: seconds) {
            case .new: break
            case .earlier(let report): return report
            case .otherMessage: throw ReadingProblem.keyReused
            }
            do {
                let view = MessageView(role: role, account: account, now: seconds)
                let submission = try await submission(request, id, agent, view, sending.submissions)
                let outboxID: OutboxID
                do { outboxID = try await sending.outbox.submit(submission).id } catch { throw SubmissionRefusal(reason: error) }
                guard let report = sending.submissions.accept(id, as: outboxID) else { throw ReadingProblem.noRecord }
                return report
            } catch {
                sending.submissions.remove(id)
                throw error
            }
        } catch let refusal as SubmissionRefusal {
            // The outbox has recorded it.
            throw refusal.workError(for: role)
        } catch {
            let problem = ReadingProblem(error)
            do {
                try await record(.submit(to: request.recipients), try request.original.map(Self.subject) ?? .account, problem.result, of: agent.id)
            } catch {
                throw ReadingProblem.noRecord.changeError(for: role)
            }
            throw problem.changeError(for: role)
        }
    }

    private func submission(
        _ request: SubmissionRequest, _ id: OperationID, _ agent: Agent, _ view: MessageView, _ submissions: Submissions
    ) async throws -> Submission {
        var composition = Composition.new
        var subject = AuditRecord.Subject.account
        var thread: ReplyThread?
        if let original = request.original {
            let folder = try possible(.read, original, view)
            (composition, thread) = try await mailbox.use { client in
                let overview = try await Self.find(original, folder, for: .read, client, view)
                let people = Composition.reply(
                    to: view.facts(of: overview, in: original.folder), replyTo: MessageView.addresses("Reply-To", of: overview))
                // A message without a proper `Message-ID` can be answered, but not as part of its thread.
                return (people, try? ReplyThread(replyingTo: overview.header))
            }
            subject = try Self.subject(original)
        }
        return Submission(
            submitter: Submitter(agent: try .init(agent.id.name), tokenID: agent.tokenID, account: account),
            message: request.message(from: sender, thread: thread), composition: composition, subject: subject,
            stamp: try MessageStamp(for: id, at: view.now, from: sender)
        ) { submissions.note($0, of: id) }
    }

    func submissions(_ id: OperationID?, of agent: Agent) throws(MailWorkError) -> SubmissionList {
        let sending = try desk(for: agent)
        guard let id else { return sending.submissions.reports(of: agent.id, in: account) }
        guard let report = sending.submissions.report(id, of: agent.id, in: account) else { throw Self.noSuchSubmission }
        return SubmissionList(submissions: [report], omitted: 0)
    }

    /// Works without the action `send` too, because it only stops something.
    func cancelSubmission(_ id: OperationID, for agent: Agent) async throws(MailWorkError) -> SubmissionReport {
        let sending = try desk(for: agent)
        // If it leaves the outbox meanwhile, the report below says how.
        if let outboxID = sending.submissions.startCancelling(id, of: agent.id, in: account), let name = try? AuditRecord.AgentName(agent.id.name) {
            _ = try? await sending.outbox.cancel(outboxID, by: name)
        }
        guard let report = sending.submissions.report(id, of: agent.id, in: account) else { throw Self.noSuchSubmission }
        return report
    }

    private func desk(for agent: Agent) throws(MailWorkError) -> SendingDesk {
        guard let role = role(agent), role.account == account else { throw ReadingProblem(Refusal.otherAccount).changeError(for: nil) }
        guard let sending else { throw ReadingProblem.cannotSend.changeError(for: role) }
        return sending
    }

    /// The same for one that is another agent's.
    private static var noSuchSubmission: MailWorkError {
        .refused("You have no such submission. PhotonMail forgets them after a while, and when it is started again.")
    }
}

/// The outbox didn't take a message.
private struct SubmissionRefusal: Error {
    let reason: OutboxRefusal

    /// The reason is for the owner. An agent only hears what its own role and message explain.
    func workError(for role: Role?) -> MailWorkError {
        if case .role(let refusal) = reason { return ReadingProblem(refusal).changeError(for: role) }
        return .refused("PhotonMail didn't accept this message, and it won't be sent. Don't try again now. Tell the user: the owner can see "
            + "the reason in the audit log.")
    }
}

extension ReadingProblem {
    fileprivate static let cannotSend = ReadingProblem(
        result: .failed(.mailServerUnavailable), answer: .notChanged("This account can't send mail."))
    fileprivate static let keyReused = ReadingProblem(
        result: .refused(.alreadyTried), answer: .notChanged("This key was used for another message."))
}
