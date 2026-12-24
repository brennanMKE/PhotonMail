package import HTTPCore
package import Policy

/// Something from a mail, which anybody may have written. It can hold instructions meant for the agent.
///
/// It is a type of its own so that nobody passes it on by accident without saying so. Printing it
/// doesn't show it, because mail doesn't belong in a log.
package struct Untrusted<Value: Sendable & Equatable>: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    package let untrustedValue: Value

    init(_ value: Value) { untrustedValue = value }

    package var description: String { "Untrusted(hidden)" }
    package var debugDescription: String { description }
}

/// Text from a mail that is cut off at a limit.
package struct MailText: Sendable, Equatable {
    package let text: Untrusted<String>
    /// The end is missing.
    package let isCut: Bool
    /// Has characters that can't be seen or that change the direction of the text around them. They can
    /// make a person see something else than an agent reads.
    package let hasHiddenCharacters: Bool

    /// - Parameters:
    ///   - limit: most bytes of UTF-8.
    ///   - isCut: it was cut off before.
    init(_ text: String, limit: Int = .max, isCut: Bool = false) {
        var kept = text
        if text.utf8.count > limit {
            var length = 0
            kept = ""
            for scalar in text.unicodeScalars {
                length += UTF8.width(scalar)
                if length > limit { break }
                kept.unicodeScalars.append(scalar)
            }
        }
        self.text = Untrusted(kept)
        self.isCut = isCut || kept.utf8.count < text.utf8.count
        hasHiddenCharacters = kept.unicodeScalars.contains(where: Self.isHidden)
    }

    private static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "\t", "\n", "\r": false
        // Emoji and several scripts need the joiners, and newsletters are full of soft hyphens.
        case "\u{200C}", "\u{200D}", "\u{AD}": false
        default: scalar.isASCII ? scalar.value < 0x20 || scalar.value == 0x7F : [.control, .format].contains(scalar.properties.generalCategory)
        }
    }

    var byteCount: Int { text.untrustedValue.utf8.count + 8 }
}

package struct Person: Sendable, Equatable {
    /// The name shown beside the address, which the sender chooses.
    package let name: MailText?
    package let address: Untrusted<String>
    /// The name has an `@`, so it may pose as another address.
    package let nameLooksLikeAddress: Bool

    var byteCount: Int { (name?.byteCount ?? 0) + address.untrustedValue.utf8.count + 16 }
}

/// The people in one header field.
package struct People: Sendable, Equatable {
    package let people: [Person]
    /// How many more there are.
    package let omitted: Int
    /// The field couldn't be read for certain, or is there twice. Other software may show other people.
    package let isDoubtful: Bool

    var byteCount: Int { people.reduce(16) { $0 + $1.byteCount } }
}

/// The flags that every mail server has. Others are left out, because their names are free text.
package enum MailFlag: String, Sendable, Hashable, CaseIterable { case seen, answered, flagged, draft, deleted }

package struct MessageHeader: Sendable, Equatable {
    package let reference: MailReference
    package let from: People
    package let replyTo: People
    package let to: People
    package let cc: People
    package let subject: MailText?
    /// What the message says about when it was written.
    package let date: MailText?
    /// The subject or the date is there twice, so other software may show another one.
    package let isDoubtful: Bool
    /// When the mail server received it, in seconds since 1970.
    package let received: Int64?
    package let flags: Set<MailFlag>
    /// Bytes of the whole message.
    package let size: UInt64?

    var byteCount: Int {
        reference.byteCount + from.byteCount + replyTo.byteCount + to.byteCount + cc.byteCount + (subject?.byteCount ?? 0)
            + (date?.byteCount ?? 0) + 64
    }
}

package struct SearchResults: Sendable, Equatable {
    /// Newest first.
    package let messages: [MessageHeader]
    /// Where to go on. `nil` if every message was looked at. A page that isn't full can have one too:
    /// then the search stopped at a limit. A full page always has one, even if nothing follows.
    package let next: SearchMark?
}

package struct FolderEntry: Sendable, Equatable {
    package enum Use: Sendable, Equatable { case inbox, all, archive, drafts, flagged, junk, sent, trash }

    package let name: Policy.FolderName
    package let use: Use?

    var byteCount: Int { name.description.utf8.count + 16 }
}

package struct FolderList: Sendable, Equatable {
    package let folders: [FolderEntry]
    /// How many more the role can see.
    package let omitted: Int
}

/// An attachment without its content.
package struct AttachmentEntry: Sendable, Equatable {
    package let number: [Int]
    /// Safe for saving. The extension can still be a dangerous one.
    package let name: Untrusted<String>?
    /// What the message says it is, such as `image/png`.
    package let type: Untrusted<String>
    /// Bytes, still encoded.
    package let encodedSize: UInt64
    /// Marked as shown within the message.
    package let isInline: Bool

    var byteCount: Int { number.count * 8 + (name?.untrustedValue.utf8.count ?? 0) + type.untrustedValue.utf8.count + 32 }
}

package struct MessageBody: Sendable, Equatable {
    package struct Piece: Sendable, Equatable {
        /// HTML is as the sender wrote it, with everything that a mail program wouldn't show.
        package let text: MailText
        package let isHTML: Bool
        /// The character set isn't certain, so characters may be wrong.
        package let isGuessed: Bool
    }

    package let reference: MailReference
    package let pieces: [Piece]
    /// `nil` if the role can't see attachments. That says nothing about whether there are any.
    package let attachments: [AttachmentEntry]?
    package let omittedAttachments: Int
    /// The message is so long that text near its end may be missing.
    package let isIncomplete: Bool
    /// Its structure is unusual, so other software may show other text.
    package let isDoubtful: Bool

    var byteCount: Int {
        reference.byteCount + pieces.reduce(0) { $0 + $1.text.byteCount + 16 } + (attachments ?? []).reduce(16) { $0 + $1.byteCount }
    }
}

package struct AttachmentList: Sendable, Equatable {
    package let reference: MailReference
    package let attachments: [AttachmentEntry]
    /// How many more there are.
    package let omitted: Int

    var byteCount: Int { attachments.reduce(reference.byteCount) { $0 + $1.byteCount } }
}

package struct AttachmentContent: Sendable, Equatable {
    package let reference: MailReference
    package let attachment: AttachmentEntry
    /// The file itself, decoded.
    package let content: Untrusted<ByteBuffer>
    /// It didn't follow its encoding, so some of it may be wrong.
    package let isDamaged: Bool

    var byteCount: Int { reference.byteCount + attachment.byteCount + content.untrustedValue.readableBytes }
}

/// What an agent gets. It only holds messages and folders that its role can see.
package enum ReadingReply: MailReply, Equatable {
    case folders(FolderList)
    case search(SearchResults)
    case header(MessageHeader)
    case text(MessageBody)
    case attachments(AttachmentList)
    case attachment(AttachmentContent)
    case changed(ChangeReport)
    /// A message that was submitted or cancelled.
    case submission(SubmissionReport)
    case submissions(SubmissionList)
    /// The folders that are watched for the agent now.
    case watching([Policy.FolderName])
    /// Only as an event.
    case watch(WatchNews)

    package var byteCount: Int {
        switch self {
        case .folders(let list): list.folders.reduce(16) { $0 + $1.byteCount }
        case .search(let results): results.messages.reduce(16) { $0 + $1.byteCount }
        case .header(let header): header.byteCount
        case .text(let body): body.byteCount
        case .attachments(let list): list.byteCount
        case .attachment(let content): content.byteCount
        case .changed(let report): report.byteCount
        case .submission: SubmissionReport.byteCount
        case .submissions(let list): (list.submissions.count + 1) * SubmissionReport.byteCount
        case .watching(let folders): folders.reduce(16) { $0 + $1.description.utf8.count }
        case .watch(let news): news.byteCount
        }
    }
}
