/// Something an agent can do. **No action includes another**: a role has exactly those it names.
package enum Action: String, Sendable, Hashable, CaseIterable {
    /// See the header of a message: people, subject, dates and flags. Listing and searching mail,
    /// and listing folders, need it too. It gives no text of the message and no attachment names.
    case headers
    /// See the text of a message. Doesn't include its header or its attachments.
    case read
    /// See the names, types and content of attachments. Doesn't include the text.
    case attachments
    /// Change flags and labels. Never the flag `\Deleted`, which leads to permanent deletion.
    case label
    /// Move a message to another folder that the role can see. Doesn't include moving to Trash.
    case move
    /// Move a message to Trash. Doesn't include other moves.
    case trash
    /// Save a draft in the account. Doesn't include sending it.
    case draft
    /// Ask to send a message. Doesn't include saving drafts.
    case send
}

/// Why a role can't be made. Holds no text from the config.
package enum RoleError: Error, Sendable, Hashable {
    package enum Part: Sendable, Hashable { case role, account, folder, group }
    package enum List: Sendable, Hashable { case folders, groups, groupMembers, recipients }
    package enum Number: Sendable, Hashable { case recipientsPerMessage, recipientsPerHour, recipientsPerDay }

    case empty(Part)
    case tooLong(Part, limit: Int)
    case controlCharacter(Part)
    case tooMany(List, limit: Int)
    /// Not a bare address such as `ann@example.com`.
    case malformedAddress
    /// Not a bare domain such as `example.com`.
    case malformedDomain
    /// Subdomains were asked for of a domain without a dot, such as `com`, or of an IP address.
    case domainTooWide
    case ageOutOfRange(limit: Int64)
    case outOfRange(Number, limit: Int)
    /// `send` is granted, but nothing says to whom.
    case sendNeedsLimits
    /// There are limits on sending, but `send` isn't granted.
    case limitsWithoutSend
    /// Without approval, the recipients must be a list of addresses that isn't empty. A domain
    /// isn't one, because anybody may get an address there.
    case approvalNeedsFixedRecipients
}

/// The owner's name for a mail account. Compared byte for byte.
package struct AccountName: Sendable, Hashable, CustomStringConvertible {
    /// Longest name, in bytes of UTF-8.
    package static let limit = 128
    private let bytes: [UInt8]

    package init(_ text: String) throws(RoleError) {
        bytes = try checked(text, as: .account, limit: Self.limit)
    }

    package var description: String { String(decoding: bytes, as: UTF8.self) }
}

/// The full name of one folder, such as `Projects/Boat`.
///
/// Compared byte for byte, except that `INBOX` ignores case, as in IMAP. There are no patterns, and
/// a folder doesn't include the folders below it. Always give the name as readable UTF-8: older IMAP
/// servers send modified UTF-7, which has to be converted first.
package struct FolderName: Sendable, Hashable, CustomStringConvertible {
    /// Longest name, in bytes of UTF-8.
    package static let limit = 1024
    /// Not a `String`, which would call two spellings of `é` equal. A server may not.
    private let bytes: [UInt8]

    package init(_ text: String) throws(RoleError) {
        let bytes = try checked(text, as: .folder, limit: Self.limit)
        let inbox = Array("INBOX".utf8)
        self.bytes = bytes.count == inbox.count && bytes.map(uppercased) == inbox ? inbox : bytes
    }

    package var description: String { String(decoding: bytes, as: UTF8.self) }
}

/// What a role may do with mail it can see, and which mail that is.
///
/// It is checked when made and can't be changed, so a role that exists is valid. Every limit has to
/// be given: there is no default that allows more. The decisions are in `Decisions.swift`.
package struct Role: Sendable, Equatable {
    package enum Folders: Sendable, Equatable {
        case any
        /// Only these. An empty set allows none.
        case only(Set<FolderName>)
    }

    package enum People: Sendable, Equatable {
        case anyone
        /// Only mail with a member of these groups in From, To or Cc. An empty list allows none.
        case only([PeopleGroup])
    }

    package enum Age: Sendable, Equatable {
        case any
        /// Only mail received at most this many seconds ago.
        case atMost(seconds: Int64)
    }

    /// Longest name of a role or a group, in bytes of UTF-8.
    package static let nameLimit = 128
    package static let folderLimit = 1000
    package static let groupLimit = 100
    /// 100 years.
    package static let ageLimit: Int64 = 100 * 366 * 24 * 60 * 60

    /// For showing. Decisions don't use it.
    package let name: String
    package let account: AccountName
    package let actions: Set<Action>
    package let folders: Folders
    package let people: People
    package let age: Age
    /// Set exactly when `actions` has `send`.
    package let sending: SendLimits?

    /// The members of every group in ``people``; `nil` for anyone.
    let members: AddressMatcher?

    package init(
        name: String, account: AccountName, actions: Set<Action>, folders: Folders, people: People, age: Age,
        sending: SendLimits?
    ) throws(RoleError) {
        _ = try checked(name, as: .role, limit: Self.nameLimit)
        if case .only(let names) = folders, names.count > Self.folderLimit {
            throw .tooMany(.folders, limit: Self.folderLimit)
        }
        if case .atMost(let seconds) = age, !(1...Self.ageLimit).contains(seconds) {
            throw .ageOutOfRange(limit: Self.ageLimit)
        }
        if actions.contains(.send), sending == nil { throw .sendNeedsLimits }
        if !actions.contains(.send), sending != nil { throw .limitsWithoutSend }
        switch people {
        case .anyone: members = nil
        case .only(let groups):
            guard groups.count <= Self.groupLimit else { throw .tooMany(.groups, limit: Self.groupLimit) }
            members = AddressMatcher(groups.lazy.flatMap(\.members))
        }
        self.name = name
        self.account = account
        self.actions = actions
        self.folders = folders
        self.people = people
        self.age = age
        self.sending = sending
    }
}

/// Limits on sending.
///
/// The numbers count recipients in To, Cc and Bcc together. Only ``recipientsPerMessage`` is checked
/// in this module. The outbox counts for each hour and day, and has limits of its own for the account
/// and the service.
package struct SendLimits: Sendable, Equatable {
    package enum Recipients: Sendable, Equatable {
        case anyone
        /// Only these. An empty list allows nobody.
        case only([AddressRule])
    }

    package enum Approval: Sendable, Equatable {
        /// The owner approves each message.
        case always
        /// Messages go out without the owner seeing them.
        case never
    }

    package static let recipientListLimit = 1000
    /// No number can be higher. It is the ceiling for the whole service in one day (docs/PLAN.md
    /// section 5).
    package static let ceiling = 500

    package let recipients: Recipients
    /// Only replies to mail that the role can see, and only to people who are in it already.
    package let repliesOnly: Bool
    package let approval: Approval
    package let recipientsPerMessage: Int
    package let recipientsPerHour: Int
    package let recipientsPerDay: Int

    /// `nil` for anyone.
    let allowed: AddressMatcher?

    package init(
        recipients: Recipients, repliesOnly: Bool, approval: Approval,
        recipientsPerMessage: Int = 10, recipientsPerHour: Int = 20, recipientsPerDay: Int = 50
    ) throws(RoleError) {
        let numbers: [(RoleError.Number, Int)] = [
            (.recipientsPerMessage, recipientsPerMessage), (.recipientsPerHour, recipientsPerHour),
            (.recipientsPerDay, recipientsPerDay),
        ]
        for (name, number) in numbers where !(1...Self.ceiling).contains(number) {
            throw .outOfRange(name, limit: Self.ceiling)
        }
        switch recipients {
        case .anyone:
            guard approval == .always else { throw .approvalNeedsFixedRecipients }
            allowed = nil
        case .only(let rules):
            guard rules.count <= Self.recipientListLimit else {
                throw .tooMany(.recipients, limit: Self.recipientListLimit)
            }
            if approval == .never, rules.isEmpty || !rules.allSatisfy(\.isAddress) {
                throw .approvalNeedsFixedRecipients
            }
            allowed = AddressMatcher(rules)
        }
        self.recipients = recipients
        self.repliesOnly = repliesOnly
        self.approval = approval
        self.recipientsPerMessage = recipientsPerMessage
        self.recipientsPerHour = recipientsPerHour
        self.recipientsPerDay = recipientsPerDay
    }
}

/// The bytes of a name that isn't empty or too long and has no ASCII control characters.
func checked(_ text: String, as part: RoleError.Part, limit: Int) throws(RoleError) -> [UInt8] {
    guard !text.isEmpty else { throw .empty(part) }
    guard text.utf8.count <= limit else { throw .tooLong(part, limit: limit) }
    guard text.utf8.allSatisfy({ $0 >= 0x20 && $0 != 0x7F }) else { throw .controlCharacter(part) }
    return Array(text.utf8)
}

private func uppercased(_ byte: UInt8) -> UInt8 { (0x61...0x7A).contains(byte) ? byte & 0xDF : byte }
