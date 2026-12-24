package import MailCore

/// The addresses in one header field of a message.
package struct AddressField: Sendable, Equatable {
    /// More addresses than this count as unreadable.
    package static let limit = 1000

    /// `nil` if they couldn't be read for certain. Then nobody in the field matches a role.
    package let addresses: [EmailAddress]?

    /// Give every field of this name in the message, and none if it has none. A second field with the
    /// same name isn't allowed in mail (RFC 5322 section 3.6), and software differs on which one it
    /// shows, so then nothing is certain.
    package init(_ fields: [AddressList]) {
        guard let list = fields.first else {
            addresses = []
            return
        }
        let found = list.mailboxes.map(\.address)
        addresses = fields.count == 1 && list.doubts.isEmpty && found.count <= Self.limit ? found : nil
    }

    /// The field wasn't fetched or couldn't be read.
    package static let unreadable = AddressField(addresses: nil)

    private init(addresses: [EmailAddress]?) { self.addresses = addresses }
}

/// What decides whether a role can see a message. All of it comes from the mailbox, never from the
/// agent.
package struct MessageFacts: Sendable, Equatable {
    package var account: AccountName
    /// The folder it was found in.
    package var folder: FolderName
    package var from: AddressField
    package var to: AddressField
    package var cc: AddressField
    /// When the server received it (`INTERNALDATE`), in seconds since 1970. Not the `Date` header,
    /// which the sender chooses. `nil` if it isn't known; then an age limit refuses the message.
    package var received: Int64?

    package init(
        account: AccountName, folder: FolderName, from: AddressField, to: AddressField, cc: AddressField,
        received: Int64?
    ) {
        self.account = account
        self.folder = folder
        self.from = from
        self.to = to
        self.cc = cc
        self.received = received
    }
}

/// Something to do with one message.
package enum MessageRequest: Sendable, Equatable {
    case headers, read, attachments, label
    case move(to: FolderName, kind: FolderKind)
    case trash

    /// The action a role needs. Moving to a folder that is Trash needs `trash` as well.
    package var action: Action {
        switch self {
        case .headers: .headers
        case .read: .read
        case .attachments: .attachments
        case .label: .label
        case .move: .move
        case .trash: .trash
        }
    }
}

/// What a folder is for, from the mailbox and not from the agent.
package enum FolderKind: Sendable, Equatable {
    case ordinary
    /// Trash, and any other folder that is emptied automatically.
    case trash
    /// The server didn't say. Nothing can be moved there.
    case unknown
}

/// A part of messages that a search looks in.
package enum SearchField: Sendable, Hashable, CaseIterable {
    case from, to, cc, bcc, subject, date, size, flags
    /// Any other header field.
    case otherHeader
    /// Only the text that `read` shows. IMAP can't promise this: its `BODY` also looks in
    /// attachments, so that is ``wholeBody``.
    case messageText
    /// Text and attachments: `BODY` in IMAP.
    case wholeBody
    /// Header, text and attachments: `TEXT` in IMAP.
    case everything
    case attachmentName

    /// The actions a role needs to search here, besides `headers`, which every search needs.
    package var needs: Set<Action> {
        switch self {
        case .from, .to, .cc, .bcc, .subject, .date, .size, .flags, .otherHeader: [.headers]
        case .messageText: [.read]
        case .wholeBody: [.read, .attachments]
        case .everything: [.headers, .read, .attachments]
        case .attachmentName: [.attachments]
        }
    }
}

/// Whether a message to be written answers another one.
package enum Composition: Sendable, Equatable {
    case new
    /// `message` is the one replied to, looked up in the mailbox, or `nil` if it wasn't found.
    /// `replyTo` is its `Reply-To`. The caller must take the thread (`In-Reply-To` and `References`)
    /// from this same message, or `repliesOnly` means nothing.
    case reply(to: MessageFacts?, replyTo: AddressField)
}

/// A message an agent wants to send. Its recipients were checked when they were made, so none is in
/// doubt.
package struct SendRequest: Sendable, Equatable {
    package var account: AccountName
    package var to: [OutgoingMailbox]
    package var cc: [OutgoingMailbox]
    package var bcc: [OutgoingMailbox]
    package var composition: Composition

    package init(
        account: AccountName, to: [OutgoingMailbox], cc: [OutgoingMailbox], bcc: [OutgoingMailbox],
        composition: Composition
    ) {
        self.account = account
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.composition = composition
    }
}
