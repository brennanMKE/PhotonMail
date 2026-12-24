/// What became of a change. There are exactly three answers.
///
/// **When it becomes uncertain.** A server can't act on a command before it has all of it. So the result is:
///
/// 1. *Not done*, whatever happens, until the end of the command is handed to the transport. For a flag or a
///    move that is the command's only line, or its last piece if a folder's name is sent as a literal. For a
///    draft it is the draft's last byte: the server was told the size, and an incomplete draft must be thrown
///    away (RFC 3501 section 6.3.11).
/// 2. *Uncertain* from then on. The bytes may arrive even if the transport reports an error. Only if it says
///    that it took none of them is the change still not done.
/// 3. Certain again once the server's answer was read and there is proof: its words about the message, or a
///    look at the message afterwards. `OK` alone isn't proof, because servers also say it when they did
///    nothing.
///
/// Nothing here repeats a change, whatever the result. After *uncertain* only the owner may decide that.
/// Printing a result shows nothing from the server.
package enum ChangeResult: Sendable, Equatable {
    /// The message is as asked for, whether or not it was before. Holds where the message is now, or `nil`
    /// if the server didn't say.
    case done(MessageReference?)
    case notDone(NotDone)
    case uncertain(Uncertain)

    package struct NotDone: Sendable, Equatable {
        package let reason: Reason
        package let serverText: OwnerText?
    }

    package struct Uncertain: Sendable, Equatable {
        package let reason: Doubt
        package let serverText: OwnerText?
    }

    /// Holds no text from the server or a message.
    package enum Reason: Error, Sendable, Equatable {
        /// The message isn't in the folder, or not any more.
        case notFound
        /// There is no folder with exactly this name that can be opened. None is ever created.
        case folderNotFound
        /// The folder's messages got new UIDs, so the reference is worthless.
        case folderRebuilt
        /// The server doesn't let this folder be changed, or doesn't keep its UIDs.
        case readOnly
        case sameFolder
        /// The folder is for deleted mail or spam, so its mail may be deleted later. Use
        /// ``Changer/moveToTrash(_:)``.
        case folderIsEmptied
        /// The server doesn't say which folder is for this, or names more than one.
        case unknownFolder(FolderInfo.Use)
        /// The server has no `MOVE`. The other ways could delete mail.
        case cannotMove
        /// The folder doesn't keep this flag.
        case flagNotKept
        /// The draft is larger than the server takes. `limit` is `nil` if it didn't say.
        case tooLarge(limit: UInt64?)
        /// An address isn't ASCII, and drafts like that aren't supported.
        case notASCII
        /// The caller couldn't give the whole draft.
        case draftUnavailable
        /// The content doesn't have the size it was said to have, or isn't made of proper lines.
        case badDraft
        /// The server said no.
        case refused(FailureReason?)
        /// The server said yes and did nothing.
        case noEffect
        /// The connection ended before the change was handed over.
        case interrupted(SessionError)
        /// Another command was running.
        case busy
    }

    package enum Doubt: Sendable, Equatable {
        /// The connection ended before the answer.
        case interrupted(SessionError)
        /// The server answered, but what it did isn't clear.
        case noProof
    }

    /// The server's own words. **For the owner only, never for an agent:** it is text from outside, and can
    /// have control characters. Printing it shows nothing.
    package struct OwnerText: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
        /// Most characters (Unicode scalars) that are kept.
        package static let limit = 500

        package let text: String

        init(_ text: String) { self.text = String(String.UnicodeScalarView(text.unicodeScalars.prefix(Self.limit))) }

        package var description: String { "OwnerText" }
        package var debugDescription: String { description }
        package var customMirror: Mirror { Mirror(self, children: [:]) }
    }
}
