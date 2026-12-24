import HTTPCore
import IMAP
import MailCore
import Policy

/// One role's view of the account during one command.
struct MessageView: Sendable {
    let role: Role
    let account: Policy.AccountName
    let now: Int64

    /// What decides about a message: our own reading of the server's headers, and when the server
    /// received it. The `Date` in the message never counts.
    func facts(of overview: MessageOverview, in folder: Policy.FolderName) -> MessageFacts {
        MessageFacts(
            account: account, folder: folder, from: Self.addresses("From", of: overview), to: Self.addresses("To", of: overview),
            cc: Self.addresses("Cc", of: overview), received: overview.received)
    }

    static func addresses(_ name: StaticString, of overview: MessageOverview) -> AddressField {
        let fields = overview.header.fields(named: name)
        // Other software may take `From : ann@example.com` for something else.
        guard !fields.contains(where: \.hasSpaceBeforeColon) else { return .unreadable }
        return AddressField(fields.map { AddressList(parsing: $0, in: overview.header) })
    }

    /// Throws unless the role may do `request` with this message. Pass `nil` if it wasn't found.
    func require(_ request: MessageRequest, _ overview: MessageOverview?, in folder: Policy.FolderName) throws(Refusal) {
        let decision = role.decide(request, on: overview.map { facts(of: $0, in: folder) }, now: now)
        if case .refused(let refusal) = decision { throw refusal }
    }

    /// Refuses what can't be allowed for any message in `folder`, to save asking the mailbox. A message
    /// still needs ``require(_:_:in:)``.
    func requirePossible(_ request: MessageRequest, in folder: Policy.FolderName) throws(Refusal) {
        guard role.actions.contains(request.action) else { throw .actionNotGranted(request.action) }
        guard role.account == account else { throw .otherAccount }
        if case .only(let names) = role.folders, !names.contains(folder) { throw .folderNotAllowed }
    }

    /// A search key that leaves out mail too old for the role. It is only a hint, with two days to spare
    /// for the server's time zone: the role is checked on each message anyway. Without it, a search would
    /// look through all the old mail, and how long that takes says something about it.
    var ageKey: SearchQuery.Key? {
        guard case .atMost(let seconds) = role.age else { return nil }
        let day: Int64 = 24 * 60 * 60
        let (start, overflow) = now.subtractingReportingOverflow(seconds + 2 * day)
        guard !overflow, start >= 0, start < 250_000_000_000 else { return nil }
        let date = CalendarDate(secondsSince1970: start)
        return (try? SearchQuery.Day(year: date.year, month: date.month, day: date.day)).map { .since($0) }
    }
}

/// A day in UTC, from the year 1970 on.
struct CalendarDate {
    let year, month, day: Int

    /// - Parameter seconds: not negative.
    init(secondsSince1970 seconds: Int64) {
        // Days since 1 March of the year 0, in cycles of 400 years.
        let days = Int(seconds / 86_400) + 719_468
        let dayOfCycle = days % 146_097
        let yearOfCycle = (dayOfCycle - dayOfCycle / 1460 + dayOfCycle / 36_524 - dayOfCycle / 146_096) / 365
        let dayOfYear = dayOfCycle - (365 * yearOfCycle + yearOfCycle / 4 - yearOfCycle / 100)
        let monthFromMarch = (5 * dayOfYear + 2) / 153
        month = monthFromMarch < 10 ? monthFromMarch + 3 : monthFromMarch - 9
        year = days / 146_097 * 400 + yearOfCycle + (month <= 2 ? 1 : 0)
        day = dayOfYear - (153 * monthFromMarch + 2) / 5 + 1
    }
}

extension MessageHeader {
    /// - Parameter people: most people for each field.
    init(_ overview: MessageOverview, in folder: Policy.FolderName, people limit: Int) {
        let header = overview.header
        func people(_ name: StaticString) -> People {
            let fields = header.fields(named: name)
            let lists = fields.map { AddressList(parsing: $0, in: header) }
            let found = lists.flatMap(\.mailboxes)
            let isDoubtful = fields.count > 1 || fields.contains(where: \.hasSpaceBeforeColon) || lists.contains { !$0.doubts.isEmpty }
            return People(people: found.prefix(limit).map(Person.init), omitted: max(0, found.count - limit), isDoubtful: isDoubtful)
        }
        func text(_ name: StaticString) -> MailText? {
            header.first(named: name).map { MailText(header.decodedText(of: $0), limit: ReadingLimits.subjectBytes) }
        }
        reference = MailReference(folder: folder, uidValidity: overview.reference.uidValidity, uid: overview.reference.uid)
        from = people("From")
        replyTo = people("Reply-To")
        to = people("To")
        cc = people("Cc")
        subject = text("Subject")
        date = text("Date")
        isDoubtful = header.fields(named: "Subject").count > 1 || header.fields(named: "Date").count > 1
        received = overview.received
        let names = Set(overview.flags.map { $0.lowercased() })
        flags = Set(MailFlag.allCases.filter { names.contains(#"\"# + $0.rawValue) })
        size = overview.size
    }
}

extension Person {
    init(_ mailbox: MailCore.Mailbox) {
        // Decoded only now, after the address was read.
        let shown = mailbox.name.map { name in
            var text = ByteBuffer()
            ByteBuffer(bytes: name).withReadableSpan { _ = EncodedWords.decode($0, into: &text) }
            return text.readableView.string(in: text)
        }
        name = shown.map { MailText($0, limit: ReadingLimits.nameBytes) }
        address = Untrusted(mailbox.address.description)
        nameLooksLikeAddress = shown?.contains("@") ?? false
    }
}

extension AttachmentEntry {
    init(_ info: AttachmentInfo) {
        number = info.number
        name = info.name.map { Untrusted($0) }
        type = Untrusted(info.type.utf8.count <= ReadingLimits.typeBytes ? info.type.lowercased() : "application/octet-stream")
        encodedSize = info.encodedSize
        isInline = info.isInline
    }
}

extension MessageBody {
    init(_ message: MessageText, _ reference: MailReference, showsAttachments: Bool) {
        self.reference = reference
        pieces = message.pieces.map { Piece(text: MailText($0.text, isCut: $0.isTruncated), isHTML: $0.isHTML, isGuessed: $0.isGuessed) }
        attachments = showsAttachments ? message.attachments.prefix(ReadingLimits.attachments).map(AttachmentEntry.init) : nil
        omittedAttachments = showsAttachments ? max(0, message.attachments.count - ReadingLimits.attachments) : 0
        isIncomplete = !message.isComplete
        // The end is always missing from a message that wasn't read whole, and a line for old mail
        // programs before the first part is normal.
        let usual: MIMEIssues = message.isComplete ? .textBeforeParts : [.textBeforeParts, .missingEnd]
        isDoubtful = !message.issues.subtracting(usual).isEmpty
    }
}

extension AttachmentList {
    init(_ all: [AttachmentInfo], _ reference: MailReference) {
        self.reference = reference
        attachments = all.prefix(ReadingLimits.attachments).map(AttachmentEntry.init)
        omitted = max(0, all.count - ReadingLimits.attachments)
    }
}

extension FolderEntry {
    /// `nil` for a folder that no role can see.
    init?(_ folder: FolderInfo) {
        guard let name = FolderNames.forPolicy(folder.name) else { return nil }
        self.name = name
        use = switch folder.use {
        case .inbox: .inbox
        case .all: .all
        case .archive: .archive
        case .drafts: .drafts
        case .flagged: .flagged
        case .junk: .junk
        case .sent: .sent
        case .trash: .trash
        case nil: nil
        }
    }
}
