package import AgentInterface

/// One configured mail account.
package struct AccountID: Hashable, Sendable {
    package let name: String
    package init(_ name: String) { self.name = name }
}

package typealias AgentID = AgentInterface.AgentID
package typealias Agent = AgentInterface.Agent

/// Something an agent asks for. Equal commands ask for the same thing.
package protocol MailCommand: Sendable, Equatable {
    /// Whether it changes nothing, so it may be stopped when nobody waits for it.
    var isRead: Bool { get }
    /// About how much memory it takes.
    var byteCount: Int { get }
}

/// What a finished command returns.
package protocol MailReply: Sendable {
    /// About how much memory it takes.
    var byteCount: Int { get }
}

/// Why a worker didn't complete a command. The text goes to the agent, so it must not contain a
/// credential or anything the agent's role hides.
package enum MailWorkError: Error, Hashable, Sendable {
    /// Policy or a limit said no. Nothing was done.
    case refused(String)
    /// It went wrong. Only for reads: a change has the two below.
    case failed(String)
    /// It went wrong before anything was changed.
    case notDone(String)
    /// The change may have been made or not, and nobody here can tell.
    case uncertain(String)
}

/// Does the mail work of one account.
package protocol MailWorker: Sendable {
    associatedtype Command: MailCommand
    associatedtype Reply: MailReply

    /// Carries out one command. Calls for one account never overlap.
    ///
    /// The task is cancelled when nobody wants a read any more, and for any command when the
    /// server stops without waiting. End soon then, but record a change first.
    func perform(_ command: Command, as id: OperationID, for agent: Agent) async throws(MailWorkError) -> Reply

    /// Whether this agent, with this token, has an open event stream now. Told when the first one opens and when the
    /// last one ends, but not at shutdown. It must return at once.
    func listening(_ isListening: Bool, _ agent: Agent)

    /// A token was revoked, or roles have changed. It must return at once.
    func accessChanged()
}

extension MailWorker {
    package func listening(_ isListening: Bool, _ agent: Agent) {}
    package func accessChanged() {}
}

/// How a command ended.
package enum MailOutcome<Reply: MailReply>: Sendable {
    case done(Reply)
    /// The command was carried out, but its reply was too large to keep.
    case doneReplyTooLarge
    /// It went wrong.
    case failed(String)
    /// The change may have been made or not. It is never repeated: the same key gives this again.
    case uncertain(String)
    /// Nothing was changed. Repeating the command with the same key tries again.
    case notDone(Reason)

    package enum Reason: Hashable, Sendable {
        case tokenRefused
        case refused(String)
        case failed(String)
        /// The agent's last stream ended before the read did.
        case nobodyWaiting
        case shuttingDown
    }

    /// Whether the same key must return this outcome rather than run the command again.
    var isFinal: Bool {
        if case .notDone = self { false } else { true }
    }

    var byteCount: Int {
        switch self {
        case .done(let reply): reply.byteCount
        case .failed(let text), .uncertain(let text), .notDone(.refused(let text)), .notDone(.failed(let text)): text.utf8.count
        case .doneReplyTooLarge, .notDone: 0
        }
    }
}

/// What an agent's stream carries.
package enum MailEvent<Reply: MailReply>: Sendable {
    /// The stream is open: everything that finishes from now on is reported on it. Always first.
    case opened
    /// The stream ends now, because it couldn't be opened, or its token or the agent's role was taken away.
    case refused(StreamRefusal)
    /// Sent again when the agent repeats a finished command with the same key.
    case finished(OperationID, MailOutcome<Reply>)
    /// The agent used the key of this operation for a different command, which was not carried
    /// out. The operation itself isn't affected.
    case keyReused(OperationID)
    /// Something that an earlier command led to, after that was finished.
    case news(Reply)

    package enum StreamRefusal: Hashable, Sendable {
        case tokenRefused
        /// The agent has no role for the account any more.
        case accountRefused
        case tooManyStreams
    }
}
