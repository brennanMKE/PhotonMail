package import HTTPCore

/// One complete response from an IMAP server.
///
/// Every `ByteView` in it points into ``bytes``. Text is as the server sent it: it is data from
/// outside, not checked, and can hold control characters.
package struct Response: Sendable, Equatable {
    package enum Content: Sendable, Equatable {
        /// The reply that ends a command.
        case tagged(tag: ByteView, Status)
        /// `* OK`, `* NO`, `* BAD`, `* PREAUTH` or `* BYE`.
        case status(Status)
        /// `+`: the server waits for the rest of a command.
        case continuation(text: ByteView)
        case capabilities([ByteView])
        case enabled([ByteView])
        case list(ListedFolder)
        case folderStatus(FolderStatus)
        /// Message numbers or UIDs, whichever the command asked for.
        case search([UInt32])
        case extendedSearch(ExtendedSearch)
        /// The flags defined in the open folder.
        case flags([ByteView])
        /// The number of messages in the open folder.
        case exists(UInt32)
        /// The message with this number is gone, and later messages move down by one.
        case expunge(UInt32)
        case fetch(FetchedMessage)
        /// Something this client doesn't use.
        case other
    }

    /// The response as received, without the literals that were handed on, and then the quoted
    /// strings that had escapes, without them.
    package internal(set) var bytes = ByteBuffer()
    package internal(set) var content = Content.other

    /// `view` as text. For showing only: invalid UTF-8 is replaced.
    package func text(_ view: ByteView) -> String { view.string(in: bytes) }
}

/// The result of a command, or news about the connection.
package struct Status: Sendable, Equatable {
    package enum Condition: Sendable, Equatable { case ok, no, bad, preauth, bye }

    /// The machine-readable part in brackets.
    package enum Code: Sendable, Equatable {
        case alert, readOnly, readWrite, tryCreate, uidNotSticky, closed
        case capabilities([ByteView])
        case permanentFlags([ByteView])
        case uidNext(UInt32)
        case uidValidity(UInt32)
        case unseen(UInt32)
        // Why something failed (RFC 9051 section 7.1).
        case authenticationFailed, authorizationFailed, expired, privacyRequired, contactAdmin
        case noPermission, inUse, expungeIssued, limit, overQuota, nonexistent, alreadyExists
        case unavailable, serverBug, clientBug, cannot
        /// The message is larger than the server takes (RFC 7889).
        case tooBig
        /// Where an added message is now (RFC 4315).
        case appendUID(uidValidity: UInt32, uid: UInt32)
        /// Where copied or moved messages were, and where they are now. `uidValidity` is the new folder's.
        case copyUID(uidValidity: UInt32, from: [ClosedRange<UInt32>], to: [ClosedRange<UInt32>])
        /// A code this client doesn't know.
        case other
    }

    package var condition: Condition
    package var code: Code?
    /// The part for people.
    package var text: ByteView
}

/// A folder from `LIST`.
package struct ListedFolder: Sendable, Equatable {
    /// Such as `\Noselect` or `\Sent`.
    package var attributes: [ByteView]
    /// What separates levels in the name; `nil` when the folder names have no levels.
    package var delimiter: UInt8?
    /// The name as sent. IMAP4rev1 servers use modified UTF-7.
    package var name: ByteView
}

/// The answer to `STATUS`.
package struct FolderStatus: Sendable, Equatable {
    package var name: ByteView
    package var messages: UInt64?
    package var uidNext: UInt64?
    package var uidValidity: UInt64?
    package var unseen: UInt64?
}

/// The answer to a search on servers with `ESEARCH`.
package struct ExtendedSearch: Sendable, Equatable {
    /// The tag of the search it answers.
    package var tag: ByteView?
    /// The numbers are UIDs.
    package var isUID = false
    package var min: UInt32?
    package var max: UInt32?
    package var count: UInt32?
    /// What was found, such as 3, 5–9 and 20. Not expanded: `1:4294967295` is a valid answer.
    package var all: [ClosedRange<UInt32>] = []
}

/// What one `FETCH` response says about a message.
package struct FetchedMessage: Sendable, Equatable {
    /// An item that couldn't be read is kept apart from one that wasn't sent, so that one odd
    /// message doesn't spoil a whole list.
    package enum Item<Value: Sendable & Equatable>: Sendable, Equatable {
        case notSent
        case unreadable
        case value(Value)
    }

    /// The message's number in the folder now.
    package var number: UInt32
    package var uid: UInt32?
    package var flags: [ByteView]?
    /// When the server received it, such as `17-Jul-1996 02:44:25 -0700`.
    package var internalDate: ByteView?
    package var size: UInt64?
    package var envelope = Item<Envelope>.notSent
    package var structure = Item<BodyStructure>.notSent
    package var sections: [Section] = []

    /// A part of the message's bytes, from `BODY[…]`.
    package struct Section: Sendable, Equatable {
        package enum Content: Sendable, Equatable {
            /// The message has no such part.
            case missing
            case bytes(ByteView)
            /// Already handed on, piece by piece.
            case handedOn(size: Int)
        }

        /// What is between the brackets, such as `1.MIME`; empty for the whole message.
        package var name: ByteView
        /// Where the bytes start in the section, when only a range was asked for.
        package var origin: UInt64?
        package var content: Content
    }
}

/// The main header fields, as the server read them.
package struct Envelope: Sendable, Equatable {
    package struct Address: Sendable, Equatable {
        package var name: ByteView?
        /// The part before the `@`, or a group's name when ``host`` is `nil`.
        package var mailbox: ByteView?
        package var host: ByteView?
    }

    package var date: ByteView?
    /// Still in its encoded form.
    package var subject: ByteView?
    package var from: [Address]
    package var sender: [Address]
    package var replyTo: [Address]
    package var to: [Address]
    package var cc: [Address]
    package var bcc: [Address]
    package var inReplyTo: ByteView?
    package var messageID: ByteView?
}

/// The parts of a message, as the server read them.
package struct BodyStructure: Sendable, Equatable {
    package struct Parameter: Sendable, Equatable {
        package var name: ByteView
        package var value: ByteView
    }

    package struct Part: Sendable, Equatable {
        /// The numbers that name this part in `BODY[…]`, such as 2 and 1 for `2.1`. Empty for a
        /// multipart that is the whole message, or the whole of an attached message.
        package var number: [Int]
        /// The index of the part that holds this one.
        package var parent: Int?
        /// `nil` for a multipart.
        package var type: ByteView?
        package var subtype: ByteView
        package var parameters: [Parameter] = []
        package var id: ByteView?
        package var description: ByteView?
        package var encoding: ByteView?
        /// Size in bytes, still encoded.
        package var size: UInt64 = 0
        package var disposition: ByteView?
        package var dispositionParameters: [Parameter] = []
        /// For an attached message.
        package var envelope: Envelope?

        package var isMultipart: Bool { type == nil }
    }

    /// Every part, each before the parts inside it.
    package internal(set) var parts: [Part] = []
}
