import HTTPCore
package import MailTransport

/// A command for changing a mailbox. Only ``Changer`` uses these, and other modules can't name them.
///
/// **What is missing is on purpose.** Nothing here can set `\Deleted`, replace a message's flags, or create,
/// rename or delete a folder. `EXPUNGE` in any form and `CLOSE` are missing, because they delete mail
/// permanently: `CLOSE` does it without a word. `COPY` is missing too: without `EXPUNGE` it can't be part of
/// a move.
///
/// Each command is about one message, so its answer is too. A server may do part of a command for many
/// messages, and then there is no true answer for all of them.
enum ChangeCommand: Sendable, Equatable {
    /// Opens a folder for changing. That replaces the open folder without deleting anything in it
    /// (RFC 3501 section 6.4.2).
    case select(FolderName)
    /// Asks whether the message is there, and for its flags.
    case look(MessageReference)
    case setFlag(Flag, Bool, MessageReference)
    case move(MessageReference, to: FolderName)
    /// `APPEND`. It names its folder and uses no UID, so no folder has to be open.
    case addDraft(FolderName, size: Int)

    /// The first two only prepare and check.
    var changesMail: Bool {
        switch self {
        case .select, .look: false
        case .setFlag, .move, .addDraft: true
        }
    }

    /// The message in the open folder.
    var message: MessageReference? {
        switch self {
        case .look(let message), .setFlag(_, _, let message), .move(let message, _): message
        case .select, .addDraft: nil
        }
    }
}

/// A flag that may be changed.
///
/// `\Deleted`, `\Draft` and `\Recent` can't be made. The first leads to permanent deletion.
package struct Flag: Sendable, Hashable, CustomStringConvertible {
    package static let keywordLimit = 64

    /// As it is sent.
    let text: String

    private init(text: String) { self.text = text }

    package static let seen = Flag(text: #"\Seen"#)
    package static let flagged = Flag(text: #"\Flagged"#)
    package static let answered = Flag(text: #"\Answered"#)

    /// Keywords with `$` have a meaning for servers and mail programs, so only harmless ones are allowed.
    private static let allowedWithDollar: Set<String> = ["$forwarded", "$important"]
    /// These teach a spam filter, and some servers move the message.
    private static let spamWords: Set<String> = ["junk", "nonjunk", "notjunk", "notspam", "spam"]

    /// A label of the owner's choice: letters, digits, `_`, `-` and `.`, and not a word for spam filters.
    package static func keyword(_ name: String) throws(CommandValueError) -> Flag {
        guard !name.isEmpty else { throw .empty }
        guard name.utf8.count <= keywordLimit else { throw .tooLong(limit: keywordLimit) }
        let lower = name.lowercased()
        if allowedWithDollar.contains(lower) { return Flag(text: name) }
        let isPlain = name.utf8.allSatisfy { byte in
            switch byte {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x5F, 0x2D, 0x2E: true
            default: false
            }
        }
        guard isPlain, !spamWords.contains(lower) else { throw .malformed }
        return Flag(text: name)
    }

    package var description: String { text }

    /// Servers ignore the case of flags.
    var key: String { text.lowercased() }

    package static func == (a: Flag, b: Flag) -> Bool { a.key == b.key }
    package func hash(into hasher: inout Hasher) { hasher.combine(key) }
}

/// Checks a draft's content on its way out, in constant memory, and holds back its last byte.
struct DraftContent: Sendable, Equatable {
    /// Most bytes in one write.
    static let pieceSize = 16 * 1024

    let size: Int
    private var count = 0
    /// The last byte so far. It isn't sent yet.
    private var last: UInt8?

    init(size: Int) { self.size = size }

    /// Returns the bytes to send now. After an error nothing more may be sent.
    mutating func add(_ piece: ByteView, in source: ByteBuffer) throws(ChangeResult.Reason) -> ByteBuffer {
        guard piece.length <= size - count else { throw .badDraft }
        var output = ByteBuffer(capacity: piece.length + 1)
        for index in piece.offset..<piece.endOffset {
            let byte = source.byte(at: index)
            // A line break is always CRLF, and `MessageWriter` writes nothing but ASCII for these drafts.
            guard byte != 0, byte < 0x80, (last == 0x0D) == (byte == 0x0A) else { throw .badDraft }
            if let last { output.append(last) }
            last = byte
        }
        count += piece.length
        return output
    }

    /// The bytes that complete the command.
    func end() throws(ChangeResult.Reason) -> ByteBuffer {
        guard count == size, let last, last == 0x0A else { throw .badDraft }
        return ByteBuffer(bytes: [last, 0x0D, 0x0A])
    }
}
