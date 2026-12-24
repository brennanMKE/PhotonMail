import HTTPCore

/// A command for an IMAP server.
///
/// **There is no command here that changes a mailbox,** and no way to give the text of one. A folder
/// is opened with `EXAMINE`, which is read-only, and bodies are fetched with `BODY.PEEK`, which
/// doesn't mark a message as read. `CLOSE` is missing because it can delete messages.
///
/// The values check themselves when they are made, so any command that exists is safe to send.
package enum Command: Sendable, Equatable {
    case capability
    case noop
    case logout
    case login(Credentials)
    /// SASL `PLAIN` (RFC 4616), which allows any characters in the password.
    case authenticate(Credentials)
    /// `ENABLE UTF8=ACCEPT` (RFC 6855).
    case enableUTF8
    /// Lists every folder.
    case list
    case status(FolderName)
    case examine(FolderName)
    case unselect
    case search(SearchQuery)
    /// Fetches from the open folder. The UIDs belong to its `uidValidity`: if the folder was rebuilt since,
    /// they may mean other messages, and the command is refused.
    case fetch(UIDSet, [FetchItem], uidValidity: UInt32)
}

/// Why a value can't be part of a command. Holds no text from the value.
package enum CommandValueError: Error, Sendable, Equatable {
    case empty
    /// CR, LF or NUL.
    case lineBreakOrNUL
    case malformed
    case tooLong(limit: Int)
    case tooMany(limit: Int)
    case tooDeep(limit: Int)
}

/// The name and password of a mail account. Printing it, also inside something else, shows neither.
package struct Credentials: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    package static let limit = 1000

    let user: String
    let password: String

    package init(user: String, password: String) throws(CommandValueError) {
        for text in [user, password] {
            guard !text.isEmpty else { throw .empty }
            try checkText(text, limit: Self.limit)
        }
        self.user = user
        self.password = password
    }

    package var description: String { "Credentials(hidden)" }
    package var debugDescription: String { description }
    package var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// UIDs of messages in one folder.
package struct UIDSet: Sendable, Equatable {
    package static let limit = 1000

    package let ranges: [ClosedRange<UInt32>]

    package init(_ ranges: [ClosedRange<UInt32>]) throws(CommandValueError) {
        guard !ranges.isEmpty else { throw .empty }
        guard ranges.count <= Self.limit else { throw .tooMany(limit: Self.limit) }
        guard ranges.allSatisfy({ $0.lowerBound > 0 }) else { throw .malformed }
        self.ranges = ranges
    }

    /// Joins neighbours, so that a long list stays short.
    package init(_ uids: some Sequence<UInt32>) throws(CommandValueError) {
        var ranges: [ClosedRange<UInt32>] = []
        for uid in uids.sorted() {
            if let last = ranges.last, uid <= last.upperBound || uid == last.upperBound + 1 {
                ranges[ranges.count - 1] = last.lowerBound...max(uid, last.upperBound)
            } else {
                ranges.append(uid...uid)
            }
        }
        try self.init(ranges)
    }
}

/// Something to fetch for each message. The UID always comes too.
package enum FetchItem: Sendable, Equatable {
    case flags, internalDate, size, envelope, structure
    /// Bytes of the message, without marking it as read. With `range`, only those bytes of the
    /// section: a server sends fewer at its end.
    case section(SectionName, range: Range<UInt32>? = nil)
}

/// What is between the brackets of `BODY[…]`.
package struct SectionName: Sendable, Equatable {
    package static let depthLimit = 100
    package static let fieldLimit = 100

    let text: String

    private init(text: String) { self.text = text }

    package static let wholeMessage = SectionName(text: "")
    package static let header = SectionName(text: "HEADER")
    /// The body of the whole message.
    package static let body = SectionName(text: "TEXT")

    /// The header fields with these names.
    package static func fields(_ names: [String]) throws(CommandValueError) -> SectionName {
        guard !names.isEmpty else { throw .empty }
        guard names.count <= fieldLimit else { throw .tooMany(limit: fieldLimit) }
        for name in names { try checkFieldName(name) }
        return SectionName(text: "HEADER.FIELDS (\(names.joined(separator: " ")))")
    }

    /// The body of a part, by its numbers in ``BodyStructure``.
    package static func part(_ number: [Int]) throws(CommandValueError) -> SectionName { SectionName(text: try path(number)) }

    /// The header of a part itself, with its type and file name.
    package static func partHeader(_ number: [Int]) throws(CommandValueError) -> SectionName {
        SectionName(text: try path(number) + ".MIME")
    }

    /// The header of the message attached as this part.
    package static func attachedHeader(_ number: [Int]) throws(CommandValueError) -> SectionName {
        SectionName(text: try path(number) + ".HEADER")
    }

    private static func path(_ number: [Int]) throws(CommandValueError) -> String {
        guard !number.isEmpty else { throw .empty }
        guard number.count <= depthLimit else { throw .tooDeep(limit: depthLimit) }
        guard number.allSatisfy({ $0 > 0 && $0 <= Int(UInt32.max) }) else { throw .malformed }
        return number.map(String.init).joined(separator: ".")
    }
}

func checkText(_ text: String, limit: Int) throws(CommandValueError) {
    guard !text.utf8.contains(where: { $0 == 0 || $0 == 0x0A || $0 == 0x0D }) else { throw .lineBreakOrNUL }
    guard text.utf8.count <= limit else { throw .tooLong(limit: limit) }
}

/// A header field's name: letters, digits and dashes only, which is all that real ones use.
func checkFieldName(_ name: String) throws(CommandValueError) {
    guard !name.isEmpty else { throw .empty }
    guard name.utf8.count <= 76 else { throw .tooLong(limit: 76) }
    guard name.utf8.allSatisfy({ byte in
        switch byte {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D: true
        default: false
        }
    }) else { throw .malformed }
}
