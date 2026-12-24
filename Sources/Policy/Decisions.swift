import MailCore

package enum Decision: Sendable, Equatable {
    case allowed
    case refused(Refusal)
}

package enum SendDecision: Sendable, Equatable {
    /// The role allows it. The outbox still counts recipients for each hour and day.
    case allowed(SendLimits.Approval)
    case refused(Refusal)
}

/// Why something was refused. It is for the owner's audit log and holds no text from mail.
///
/// **An agent only gets ``answer``.** The reason would tell it about mail that it can't see.
package enum Refusal: Error, Sendable, Hashable {
    case actionNotGranted(Action)
    case otherAccount
    /// Nothing was found: the message or folder doesn't exist.
    case notFound
    case folderNotAllowed
    /// Nobody in From, To or Cc is in the role's groups.
    case peopleNotAllowed
    /// As above, but a field couldn't be read for certain, so somebody in it may be.
    case peopleUncertain
    case tooOld
    case dateUnknown
    /// Received later than now, by more than clocks differ.
    case dateInFuture
    case destinationNotAllowed
    case destinationUnknown
    case noRecipients
    case tooManyRecipients(limit: Int)
    /// The position counts from 0 through To, Cc and Bcc.
    case recipientNotAllowed(position: Int)
    case notAReply
    /// The recipient isn't in the message replied to.
    case recipientNotInThread(position: Int)

    /// What an agent may be told.
    package enum Answer: Sendable, Hashable {
        /// Also for everything that exists but is outside the role.
        case notFound
        case actionNotGranted(Action)
        case noRecipients
        case tooManyRecipients(limit: Int)
        case recipientNotAllowed(position: Int)
        case notAReply
        case recipientNotInThread(position: Int)
    }

    package var answer: Answer {
        switch self {
        case .otherAccount, .notFound, .folderNotAllowed, .peopleNotAllowed, .peopleUncertain, .tooOld, .dateUnknown,
             .dateInFuture, .destinationNotAllowed, .destinationUnknown: .notFound
        // These depend only on the role and on what the agent itself gave or can see.
        case .actionNotGranted(let action): .actionNotGranted(action)
        case .noRecipients: .noRecipients
        case .tooManyRecipients(let limit): .tooManyRecipients(limit: limit)
        case .recipientNotAllowed(let position): .recipientNotAllowed(position: position)
        case .notAReply: .notAReply
        case .recipientNotInThread(let position): .recipientNotInThread(position: position)
        }
    }
}

/// Decisions. `now` is in seconds since 1970.
///
/// Whether the role has the action is always checked first, so that answer never depends on what is in
/// the mailbox.
extension Role {
    /// How far ahead of `now` a message may be received, because clocks differ: one day.
    package static let clockTolerance: Int64 = 24 * 60 * 60

    /// Whether the role may do `request` with a message. Pass `nil` for a message that wasn't found,
    /// so that it gets the same answer as one outside the role.
    package func decide(_ request: MessageRequest, on message: MessageFacts?, now: Int64) -> Decision {
        decision { () throws(Refusal) in
            try require(request.action)
            try requireVisible(message, now: now)
            guard case .move(let destination, let kind) = request else { return }
            guard allows(destination) else { throw .destinationNotAllowed }
            switch kind {
            case .ordinary: break
            case .trash: try require(.trash)
            case .unknown: throw .destinationUnknown
            }
        }
    }

    /// Whether the role may search `fields` in a folder, or list the folder if there are none.
    ///
    /// The results must still go through ``visible(_:now:facts:)``.
    package func decideSearch(of fields: Set<SearchField>, in folder: FolderName, account: AccountName) -> Decision {
        decision { () throws(Refusal) in
            try require(.headers)
            let needed = fields.reduce(into: Set<Action>()) { $0.formUnion($1.needs) }
            for action in Action.allCases where needed.contains(action) { try require(action) }
            guard account == self.account else { throw .otherAccount }
            guard allows(folder) else { throw .folderNotAllowed }
        }
    }

    /// The results of a search or a list that the role can see, in the same order.
    ///
    /// Use this before anything is counted, cut off at a limit or split into pages: a number that
    /// includes other mail answers questions about it. The message counts a server gives for a folder
    /// include other mail too.
    package func visible<Message>(_ results: [Message], now: Int64, facts: (Message) -> MessageFacts) -> [Message] {
        results.filter { decide(.headers, on: facts($0), now: now) == .allowed }
    }

    /// The folders that the role can see, in the same order.
    package func visibleFolders(_ folders: [FolderName], in account: AccountName) -> [FolderName] {
        guard actions.contains(.headers), account == self.account else { return [] }
        return folders.filter(allows)
    }

    /// Whether the role may save a draft. Its recipients aren't limited, because it isn't sent. A
    /// draft that answers a message needs one that the role can see.
    package func decideDraft(_ composition: Composition, in account: AccountName, now: Int64) -> Decision {
        decision { () throws(Refusal) in
            try require(.draft)
            guard account == self.account else { throw .otherAccount }
            if case .reply(let message, _) = composition { try requireVisible(message, now: now) }
        }
    }

    /// Whether the role may send a message, and whether the owner has to approve it.
    ///
    /// Every recipient has to be allowed, or nothing is sent. A reply needs a message that the role
    /// can see, also when the role may send other mail.
    package func decide(_ request: SendRequest, now: Int64) -> SendDecision {
        do throws(Refusal) {
            try require(.send)
            guard let sending else { throw .actionNotGranted(.send) }
            guard request.account == account else { throw .otherAccount }
            // Counted before they are looked at, because there may be very many.
            let count = request.to.count + request.cc.count + request.bcc.count
            guard count > 0 else { throw .noRecipients }
            guard count <= sending.recipientsPerMessage else {
                throw .tooManyRecipients(limit: sending.recipientsPerMessage)
            }
            let recipients = (request.to + request.cc + request.bcc).map(\.address)

            switch request.composition {
            case .new:
                if sending.repliesOnly { throw .notAReply }
            case .reply(let found, let replyTo):
                let message = try requireVisible(found, now: now)
                guard sending.repliesOnly else { break }
                let fields = [message.from, replyTo, message.to, message.cc]
                let thread = AddressMatcher(addresses: fields.flatMap { $0.addresses ?? [] })
                if let position = recipients.firstIndex(where: { !thread.contains($0) }) {
                    throw .recipientNotInThread(position: position)
                }
            }
            if let allowed = sending.allowed, let position = recipients.firstIndex(where: { !allowed.contains($0) }) {
                throw .recipientNotAllowed(position: position)
            }
            return .allowed(sending.approval)
        } catch {
            return .refused(error)
        }
    }

    // MARK: Checks

    private func decision(_ checks: () throws(Refusal) -> Void) -> Decision {
        do throws(Refusal) {
            try checks()
            return .allowed
        } catch {
            return .refused(error)
        }
    }

    private func require(_ action: Action) throws(Refusal) {
        guard actions.contains(action) else { throw .actionNotGranted(action) }
    }

    private func allows(_ folder: FolderName) -> Bool {
        switch folders {
        case .any: true
        case .only(let names): names.contains(folder)
        }
    }

    /// Returns the message if it exists and is within every limit on mail.
    @discardableResult
    private func requireVisible(_ found: MessageFacts?, now: Int64) throws(Refusal) -> MessageFacts {
        guard let message = found else { throw .notFound }
        guard message.account == account else { throw .otherAccount }
        guard allows(message.folder) else { throw .folderNotAllowed }
        if case .atMost(let limit) = age {
            guard let received = message.received else { throw .dateUnknown }
            let (seconds, overflow) = now.subtractingReportingOverflow(received)
            // An overflow means one of the two is nonsense.
            guard !overflow else { throw .dateUnknown }
            guard seconds >= -Self.clockTolerance else { throw .dateInFuture }
            guard seconds <= limit else { throw .tooOld }
        }
        if let members {
            let fields = [message.from, message.to, message.cc]
            // One certain match is enough, whatever the other fields hold.
            guard fields.contains(where: { $0.addresses?.contains(where: members.contains) ?? false }) else {
                throw fields.contains { $0.addresses == nil } ? .peopleUncertain : .peopleNotAllowed
            }
        }
        return message
    }
}
