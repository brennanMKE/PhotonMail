package import IMAP
package import MailTransport
package import Policy

/// One message, as agents name it. An agent can make one up, so it proves nothing: the message is
/// looked up and checked every time.
package struct MailReference: Sendable, Hashable {
    package let folder: Policy.FolderName
    package let uidValidity: UInt32
    package let uid: UInt32

    package init(folder: Policy.FolderName, uidValidity: UInt32, uid: UInt32) {
        self.folder = folder
        self.uidValidity = uidValidity
        self.uid = uid
    }

    var byteCount: Int { folder.description.utf8.count + 8 }
}

/// Where a search goes on: with messages that have a lower UID than ``before``.
///
/// It holds nothing that an agent may not know. `before` is either the UID of the last message that the
/// agent was given, or a round number (see ``ReadingLimits/examinedMessages``), never the UID of a
/// message outside the role. It needs no protection either: one that an agent makes up only searches
/// other messages, and the role is checked on each of them.
package struct SearchMark: Sendable, Hashable {
    package let uidValidity: UInt32
    package let before: UInt32

    package init(uidValidity: UInt32, before: UInt32) {
        self.uidValidity = uidValidity
        self.before = before
    }
}

/// A search in one folder, or a list of the folder if there are no keys. Newest messages come first.
package struct SearchRequest: Sendable, Equatable {
    /// How many messages one page may have.
    package static let limits = 1...50

    package let folder: Policy.FolderName
    package let keys: [SearchQuery.Key]
    package let limit: Int
    package let mark: SearchMark?

    /// - Parameter mark: from the page before this one.
    package init(
        in folder: Policy.FolderName, for keys: [SearchQuery.Key] = [], limit: Int = 20, after mark: SearchMark? = nil
    ) throws(CommandValueError) {
        guard Self.limits.contains(limit) else { throw .malformed }
        // With the two keys that may be added to it.
        _ = try SearchQuery(keys + [.uids(try UIDSet([1...1])), .since(try .init(year: 1970, month: 1, day: 1))])
        self.folder = folder
        self.keys = keys
        self.limit = limit
        self.mark = mark
    }

    /// What the role must be allowed to search.
    var fields: Set<SearchField> { keys.reduce(into: []) { Self.add($1, to: &$0) } }

    private static func add(_ key: SearchQuery.Key, to fields: inout Set<SearchField>) {
        switch key {
        case .from: fields.insert(.from)
        case .to: fields.insert(.to)
        case .cc: fields.insert(.cc)
        case .bcc: fields.insert(.bcc)
        case .subject: fields.insert(.subject)
        // IMAP looks in attachments too.
        case .body: fields.insert(.wholeBody)
        case .text: fields.insert(.everything)
        case .header: fields.insert(.otherHeader)
        case .since, .before: fields.insert(.date)
        case .seen, .unseen, .answered, .unanswered, .flagged, .unflagged, .draft, .notDraft: fields.insert(.flags)
        case .larger, .smaller: fields.insert(.size)
        // Every search needs `headers`, and the results are filtered.
        case .uids: break
        case .not(let key): add(key, to: &fields)
        case .or(let first, let second):
            add(first, to: &fields)
            add(second, to: &fields)
        case .and(let keys): for key in keys { add(key, to: &fields) }
        }
    }

    var byteCount: Int { folder.description.utf8.count + keys.reduce(32) { $0 + Self.byteCount(of: $1) } }

    private static func byteCount(of key: SearchQuery.Key) -> Int {
        let content = switch key {
        case .from(let text), .to(let text), .cc(let text), .bcc(let text), .subject(let text), .body(let text), .text(let text):
            text.utf8.count
        case .header(let name, let text): name.utf8.count + text.utf8.count
        case .since, .before: 16
        case .seen, .unseen, .answered, .unanswered, .flagged, .unflagged, .draft, .notDraft, .larger, .smaller: 0
        case .uids(let uids): uids.ranges.count * 8
        case .not(let key): byteCount(of: key)
        case .or(let first, let second): byteCount(of: first) + byteCount(of: second)
        case .and(let keys): keys.reduce(0) { $0 + byteCount(of: $1) }
        }
        return 16 + content
    }
}

/// What an agent can ask for. Only ``change(_:)`` changes mail, and only ``submit(_:)`` can lead to one being sent.
package enum ReadingCommand: MailCommand {
    /// The folders that the role can see.
    case folders
    case search(SearchRequest)
    /// People, subject, dates and flags of one message.
    case header(MailReference)
    /// The text of one message.
    case text(MailReference)
    /// The attachments of one message, without their content or the text.
    case attachments(of: MailReference)
    /// One attachment, by its number in ``AttachmentList/attachments`` or ``MessageBody/attachments``.
    case attachment([Int], of: MailReference)
    case change(ChangeRequest)
    /// Puts a message into the outbox.
    case submit(SubmissionRequest)
    /// What became of the agent's own submissions: one, or `nil` for all.
    case submissions(OperationID?)
    case cancelSubmission(OperationID)
    /// Tells the agent's event streams about new mail in these folders, and in no others. See ``WatchDesk``.
    case watch([Policy.FolderName])

    package var isRead: Bool {
        switch self {
        case .folders, .search, .header, .text, .attachments, .attachment, .submissions, .watch: true
        case .change, .submit, .cancelSubmission: false
        }
    }

    package var byteCount: Int {
        switch self {
        case .folders: 0
        case .search(let request): request.byteCount
        case .header(let reference), .text(let reference), .attachments(let reference): reference.byteCount
        case .attachment(let number, let reference): number.count * 8 + reference.byteCount
        case .change(let request): request.byteCount
        case .submit(let request): request.byteCount
        case .submissions, .cancelSubmission: 32
        case .watch(let folders): folders.reduce(0) { $0 + $1.description.utf8.count }
        }
    }
}
