import AgentInterface
import HTTPCore

/// What agents get, as JSON. REST and MCP both use this.
///
/// Whatever is from mail is an ``Untrusted`` value, and ``untrusted(_:)`` is the only way to write one:
/// it ends up in a field named `untrusted`.
extension JSONOutput {
    static func untrusted(_ text: Untrusted<String>, cut: Bool = false, hidden: Bool = false) -> JSONOutput {
        var members: [Member] = [.init("untrusted", .string(text.untrustedValue))]
        members.add("cut", ifTrue: cut)
        members.add("hiddenCharacters", ifTrue: hidden)
        return .object(members)
    }

    static func untrusted(_ text: MailText) -> JSONOutput { untrusted(text.text, cut: text.isCut, hidden: text.hasHiddenCharacters) }
}

extension [JSONOutput.Member] {
    /// Facts that are rarely true are left out when they aren't.
    fileprivate mutating func add(_ key: StaticString, ifTrue isTrue: Bool) { if isTrue { append(.init(key, .boolean(true))) } }
    fileprivate mutating func add(_ key: StaticString, _ value: JSONOutput?) { if let value { append(.init(key, value)) } }
}

extension ReadingReply {
    /// The content of an attachment isn't in it: see ``MailOutcome/file``.
    var json: JSONOutput {
        var members: [JSONOutput.Member] = []
        switch self {
        // They have no text from mail.
        case .folders, .changed, .submission, .submissions, .watching, .watch: break
        case .search, .header, .text, .attachments, .attachment: members.append(.init("notice", .string(ReadingForm.notice)))
        }
        switch self {
        case .folders(let list):
            members.add("folders", .array(list.folders.map(\.json)))
            members.add("omitted", .integer(Int64(list.omitted)))
        case .search(let results):
            members.add("messages", .array(results.messages.map { .object($0.members) }))
            members.add("next", results.next.map { .string($0.text) })
        case .header(let header): members += header.members
        case .text(let body): members += body.members
        case .attachments(let list):
            members.add("message", .string(list.reference.text))
            members.add("attachments", .array(list.attachments.map(\.json)))
            members.add("omitted", .integer(Int64(list.omitted)))
        case .attachment(let content):
            members.add("message", .string(content.reference.text))
            members.add("attachment", content.attachment.json)
            members.add("size", .integer(Int64(content.content.untrustedValue.readableBytes)))
            members.add("damaged", ifTrue: content.isDamaged)
        case .changed(let report):
            members.add("change", "done")
            members.add("message", report.message.map { .string($0.text) })
            members.add("note", report.note.map { .string($0) })
        case .submission(let report): members += report.members
        case .submissions(let list):
            members.add("submissions", .array(list.submissions.map { .object($0.members) }))
            members.add("omitted", list.omitted > 0 ? .integer(Int64(list.omitted)) : nil)
        case .watching(let folders):
            members.add("watching", .array(folders.map { .string($0.description) }))
            members.add("note", folders.isEmpty ? nil : .string(
                "The event watching says for each folder when it begins. Search the folder after that, to miss nothing."))
        case .watch(let news): return news.json
        }
        return .object(members)
    }
}

extension WatchNews {
    var name: StaticString {
        switch self {
        case .started: "watching"
        case .newMail: "new_mail"
        case .searchAgain: "search_again"
        case .ended: "watch_ended"
        }
    }

    var json: JSONOutput {
        switch self {
        case .started(let folder), .searchAgain(let folder): return ["folder": .string(folder.description)]
        case .ended(let folder, let reason): return ["folder": .string(folder.description), "reason": .string(reason.rawValue)]
        case .newMail(let folder, let messages, let omitted):
            var members: [JSONOutput.Member] = [
                .init("folder", .string(folder.description)), .init("messages", .array(messages.map { .string($0.text) })),
            ]
            members.add("omitted", omitted > 0 ? .integer(Int64(omitted)) : nil)
            return .object(members)
        }
    }
}

extension ChangeReport {
    fileprivate var note: String? {
        switch kind {
        case .flag: nil
        case .move, .trash: message == nil ? "The old \"message\" doesn't work any more. The new one isn't known." : nil
        case .draft: "It is saved as a draft and wasn't sent."
        }
    }
}

extension SubmissionReport {
    fileprivate var members: [JSONOutput.Member] {
        var members: [JSONOutput.Member] = [.init("submission", .string(id.description)), .init("state", .string(state.rawValue))]
        members.add("submitted", MessageHeader.time(submitted).map { .string($0) })
        members.append(.init("note", .string(note)))
        return members
    }

    private var note: String {
        switch state {
        case _ where isCancelling: "It is on its way. It is held back if that is still possible. Ask for its state again."
        case .waitingForApproval: "It wasn't sent. It waits until the owner approves it, for 24 hours at most. Don't submit it again."
        case .ready: "It wasn't sent yet, and goes out as soon as the mail server can be reached. Don't submit it again."
        case .sending: "It is being sent. Ask for its state again."
        case .sent: "The mail server took it."
        case .notSent: "Nobody got it, and it won't be sent. Tell the user: the owner can see the reason in the audit log."
        case .unknown: "It may have been sent or not. Don't submit it again. Tell the user."
        case .expired: "It waited too long. Nobody got it, and it won't be sent."
        case .cancelled: "Nobody got it, and it won't be sent."
        }
    }
}

extension FolderEntry {
    fileprivate var json: JSONOutput {
        var members: [JSONOutput.Member] = [.init("name", .string(name.description))]
        members.add("use", use.map { .string("\($0)") })
        return .object(members)
    }
}

extension MessageHeader {
    fileprivate var members: [JSONOutput.Member] {
        var members: [JSONOutput.Member] = [.init("message", .string(reference.text)), .init("from", from.json)]
        // Most messages don't have these.
        members.add("replyTo", replyTo.isEmpty ? nil : replyTo.json)
        members.add("to", to.json)
        members.add("cc", cc.isEmpty ? nil : cc.json)
        members.add("subject", subject.map(JSONOutput.untrusted))
        members.add("date", date.map(JSONOutput.untrusted))
        members.add("doubtful", ifTrue: isDoubtful)
        members.add("received", received.flatMap(Self.time).map { .string($0) })
        members.add("flags", .array(MailFlag.allCases.filter(flags.contains).map { .string($0.rawValue) }))
        members.add("size", size.map { .integer(Int64(clamping: $0)) })
        return members
    }

    /// RFC 3339, in UTC. `nil` before 1970 and after the year 9999.
    static func time(_ seconds: Int64) -> String? {
        guard (0..<253_402_300_800).contains(seconds) else { return nil }
        let date = CalendarDate(secondsSince1970: seconds)
        func two(_ number: Int) -> String { number < 10 ? "0\(number)" : "\(number)" }
        let second = Int(seconds % 86_400)
        return "\(date.year)-\(two(date.month))-\(two(date.day))T\(two(second / 3600)):\(two(second / 60 % 60)):\(two(second % 60))Z"
    }
}

extension People {
    fileprivate var isEmpty: Bool { people.isEmpty && omitted == 0 && !isDoubtful }

    fileprivate var json: JSONOutput {
        let list = people.map { person in
            var members: [JSONOutput.Member] = [.init("address", .untrusted(person.address))]
            members.add("name", person.name.map(JSONOutput.untrusted))
            members.add("nameLooksLikeAddress", ifTrue: person.nameLooksLikeAddress)
            return JSONOutput.object(members)
        }
        var members: [JSONOutput.Member] = [.init("people", .array(list))]
        members.add("omitted", omitted > 0 ? .integer(Int64(omitted)) : nil)
        members.add("doubtful", ifTrue: isDoubtful)
        return .object(members)
    }
}

extension MessageBody {
    fileprivate var members: [JSONOutput.Member] {
        var members: [JSONOutput.Member] = [.init("message", .string(reference.text))]
        members.add("parts", .array(pieces.map { piece in
            var members: [JSONOutput.Member] = [.init("format", piece.isHTML ? "html" : "plain"), .init("text", .untrusted(piece.text))]
            members.add("guessedCharset", ifTrue: piece.isGuessed)
            return .object(members)
        }))
        members.add("attachments", attachments.map { .array($0.map(\.json)) })
        members.add("omittedAttachments", omittedAttachments > 0 ? .integer(Int64(omittedAttachments)) : nil)
        members.add("incomplete", ifTrue: isIncomplete)
        members.add("doubtful", ifTrue: isDoubtful)
        return members
    }
}

extension AttachmentEntry {
    fileprivate var json: JSONOutput {
        var members: [JSONOutput.Member] = [.init("number", .string(number.map(String.init).joined(separator: ".")))]
        members.add("name", name.map { .untrusted($0) })
        members.add("type", .untrusted(type))
        members.add("encodedSize", .integer(Int64(clamping: encodedSize)))
        members.add("inline", ifTrue: isInline)
        return .object(members)
    }
}

// MARK: Outcomes

extension MailOutcome<ReadingReply> {
    /// The file, if this is one. It is only ever given as a download or as base64.
    var file: AttachmentContent? {
        if case .done(.attachment(let content)) = self { content } else { nil }
    }

    /// What kept the command from giving a result: a word for programs, and a text for the agent. `nil` if
    /// there is a result.
    var problem: (outcome: JSONOutput, reason: JSONOutput?, detail: String)? {
        switch self {
        case .done: nil
        case .doneReplyTooLarge: ("done_reply_too_large", nil, "The result is too large.")
        case .failed(let text): ("failed", nil, text)
        case .uncertain(let text): ("uncertain", nil, text)
        case .notDone(.refused(let text)): ("not_done", "refused", text)
        case .notDone(.failed(let text)): ("not_done", "failed", text)
        case .notDone(.tokenRefused): ("not_done", "token_refused", "The token isn't valid any more.")
        case .notDone(.nobodyWaiting): ("not_done", "nobody_waiting", "Nobody was waiting for this, so it was stopped.")
        case .notDone(.shuttingDown): ("not_done", "shutting_down", "PhotonMail is stopping. Try again later.")
        }
    }

    /// For REST.
    func json(for id: OperationID) -> JSONOutput {
        var members: [JSONOutput.Member] = [.init("operation", .string(id.description))]
        if case .done(let reply) = self {
            members += [.init("outcome", "done"), .init("result", reply.json)]
        } else if let problem {
            members.append(.init("outcome", problem.outcome))
            members.add("reason", problem.reason)
            members.append(.init("detail", .string(problem.detail)))
        }
        return .object(members)
    }

    /// The result of an MCP tool. Text only: `structuredContent` would send everything twice.
    func toolResult(id: OperationID) -> [JSONOutput.Member] {
        if let problem { return Self.toolProblem(problem.detail) }
        guard case .done(let reply) = self else { return [] }
        var content: [JSONOutput] = [["type": "text", "text": .encoded(reply.json)]]
        if let file {
            // The type is ours, not the sender's, which is in the text and marked there.
            content.append(["type": "resource", "resource": [
                "uri": .string("photonmail:attachment/\(id)"), "mimeType": "application/octet-stream", "blob": .base64(file.content.untrustedValue),
            ]])
        }
        return [.init("content", .array(content)), .init("isError", .boolean(false))]
    }

    /// A problem that the model should hear about.
    static func toolProblem(_ text: String) -> [JSONOutput.Member] {
        [.init("content", [["type": "text", "text": .string(text)]]), .init("isError", .boolean(true))]
    }
}
