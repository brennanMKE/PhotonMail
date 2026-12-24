package import HTTPCore
package import MailTransport

/// The rules of one IMAP connection, without the connection.
///
/// Give it what happens and do what it says. One command runs at a time.
package struct Session: Sendable {
    package enum Event: Sendable {
        /// Start a command.
        case command(Command)
        case response(Response)
        /// The server closed the connection.
        case ended
        case failed(ConnectionFailure)
    }

    /// Why there will be no more responses.
    package enum ConnectionFailure: Sendable, Equatable {
        case connection(MailConnectionError)
        case unreadable(ResponseError)
    }

    package enum Action: Sendable {
        /// Wait for the next response.
        case wait
        /// Send these bytes, then wait. They can hold a password.
        case send(ByteBuffer)
        /// The server's greeting came: commands can start.
        case ready
        /// The response answers the current command. Then wait.
        case deliver(Response)
        /// The current command is done.
        case finished(CommandResult)
        /// The command wasn't sent. The connection is as it was.
        case refuse(CommandRefusal)
        /// Close the connection.
        case close(SessionError)
    }

    /// The open folder.
    package struct Folder: Sendable, Equatable {
        package let name: FolderName
        /// Changes when the server gives the folder's messages new UIDs.
        package let uidValidity: UInt32
        /// The next new message has at least this UID.
        package var uidNext: UInt32?
        package var messageCount: UInt32
    }

    package enum State: Sendable, Equatable {
        case waitingForGreeting
        case notAuthenticated
        case authenticated
        case open(Folder)
        case closed
    }

    package private(set) var state = State.waitingForGreeting
    /// What the server can do, or `nil` if it must be asked with ``Command/capability``. What it said
    /// before the login is forgotten after it.
    package private(set) var capabilities: Capabilities?

    /// A command is running, or stopped in the middle of its answer.
    package var isBusy: Bool { current != nil }

    private let isSecure: Bool
    private var encoder = CommandEncoder()
    private var current: Running?
    private var lastNumber: UInt32 = 0

    private struct Running: Sendable {
        var command: Command
        var tag: String
        /// What to send each time the server says `+`.
        var pieces: ArraySlice<ByteBuffer>
        var capabilities: Capabilities?
        // For `EXAMINE`.
        var messageCount: UInt32?
        var uidValidity: UInt32?
        var uidNext: UInt32?
    }

    /// - Parameter isSecure: the connection uses TLS. Without it, a login is refused.
    package init(isSecure: Bool) { self.isSecure = isSecure }

    package mutating func handle(_ event: Event) -> Action {
        guard state != .closed else { return .close(.closed) }
        let action = switch event {
        case .command(let command): start(command)
        case .response(let response): receive(response)
        case .ended: Action.close(.connectionLost)
        case .failed(let failure): Action.close(Self.error(for: failure))
        }
        if case .close = action { end() }
        return action
    }

    private mutating func end() {
        state = .closed
        current = nil
        capabilities = nil
    }

    private static func error(for failure: ConnectionFailure) -> SessionError {
        switch failure {
        case .connection(.timedOut): .timedOut
        case .connection(.cancelled): .cancelled
        case .connection(.notSecure): .notSecure
        case .connection(.connectionLost): .connectionLost
        case .unreadable(let error): .unreadable(error)
        }
    }

    // MARK: Commands

    private mutating func start(_ command: Command) -> Action {
        if let refusal = refusal(of: command) { return .refuse(refusal) }
        lastNumber += 1
        encoder.hasShortLiterals = capabilities?.has("LITERAL-") == true || capabilities?.has("LITERAL+") == true
        encoder.hasInitialResponse = capabilities?.has("SASL-IR") == true
        encoder.hasExtendedSearch = capabilities?.has("ESEARCH") == true || capabilities?.has("IMAP4rev2") == true
        let pieces = encoder.encode(command, number: lastNumber).pieces
        // The server closes the open folder first, whether or not it can open the new one.
        if case .examine = command { state = .authenticated }
        current = Running(command: command, tag: CommandEncoder.tag(lastNumber), pieces: pieces.dropFirst())
        return .send(pieces[0])
    }

    private func refusal(of command: Command) -> CommandRefusal? {
        guard current == nil else { return .busy }
        guard state != .waitingForGreeting else { return .wrongState }
        switch command {
        case .capability, .noop, .logout:
            return nil
        case .login, .authenticate:
            guard isSecure else { return .notSecure }
            guard state == .notAuthenticated else { return .wrongState }
            if case .login = command { return capabilities?.has("LOGINDISABLED") == true ? .notSupported : nil }
            return capabilities?.has("AUTH=PLAIN") == true ? nil : .notSupported
        case .enableUTF8:
            guard state == .authenticated else { return .wrongState }
            guard let capabilities, capabilities.has("ENABLE"), capabilities.has("UTF8=ACCEPT") || capabilities.has("UTF8=ONLY") else {
                return .notSupported
            }
            return nil
        case .list, .status, .examine:
            return state == .notAuthenticated ? .wrongState : nil
        case .unselect:
            guard case .open = state else { return .wrongState }
            return capabilities?.has("UNSELECT") == true || capabilities?.has("IMAP4rev2") == true ? nil : .notSupported
        case .search:
            guard case .open = state else { return .wrongState }
            return nil
        case .fetch(_, _, let uidValidity):
            guard case .open(let folder) = state else { return .wrongState }
            return folder.uidValidity == uidValidity ? nil : .folderRebuilt
        }
    }

    // MARK: Responses

    private mutating func receive(_ response: Response) -> Action {
        if state == .waitingForGreeting { return greet(response) }
        switch response.content {
        case .tagged(let tag, let status):
            guard let running = current, response.text(tag) == running.tag, running.pieces.isEmpty || status.condition != .ok else {
                return .close(.protocolViolation)
            }
            return finish(running, status, in: response)
        case .continuation:
            guard let piece = current?.pieces.popFirst() else { return .close(.protocolViolation) }
            return .send(piece)
        case .status(let status):
            return note(status, in: response)
        case .capabilities(let names):
            learn(Capabilities(names, in: response))
        case .enabled(let names):
            if case .enableUTF8 = current?.command, names.contains(where: { $0.equalsCaseInsensitive("UTF8=ACCEPT", in: response.bytes) }) {
                encoder.isUTF8 = true
            }
        case .exists(let count):
            if case .examine = current?.command { current?.messageCount = count } else { updateFolder { $0.messageCount = count } }
        case .expunge:
            updateFolder { if $0.messageCount > 0 { $0.messageCount -= 1 } }
        case .list:
            if case .list = current?.command { return .deliver(response) }
        case .folderStatus:
            if case .status = current?.command { return .deliver(response) }
        case .search:
            if case .search = current?.command { return .deliver(response) }
        case .extendedSearch(let result):
            guard case .search = current?.command, result.isUID, result.tag.map(response.text) == current?.tag else { break }
            return .deliver(response)
        case .fetch(let message):
            return receive(message, in: response)
        case .flags, .other:
            break
        }
        return .wait
    }

    private mutating func greet(_ response: Response) -> Action {
        guard case .status(let status) = response.content else { return .close(.protocolViolation) }
        switch status.condition {
        case .ok:
            state = .notAuthenticated
            if case .capabilities(let names)? = status.code { capabilities = Capabilities(names, in: response) }
            return .ready
        case .bye:
            return .close(.closedByServer(status.code?.reason))
        case .preauth, .no, .bad:
            // Already logged in, but as whom?
            return .close(.protocolViolation)
        }
    }

    private mutating func note(_ status: Status, in response: Response) -> Action {
        if status.condition == .bye {
            // The tagged reply to a logout comes after this.
            if case .logout = current?.command { return .wait }
            return .close(.closedByServer(status.code?.reason))
        }
        guard status.condition != .preauth else { return .close(.protocolViolation) }
        switch status.code {
        case .capabilities(let names)?:
            learn(Capabilities(names, in: response))
        case .uidValidity(let value)?:
            if case .examine = current?.command {
                current?.uidValidity = value
            } else if case .open(let folder) = state, folder.uidValidity != value {
                return .close(.folderRebuilt)
            }
        case .uidNext(let value)?:
            if case .examine = current?.command { current?.uidNext = value } else { updateFolder { $0.uidNext = value } }
        default:
            break
        }
        return .wait
    }

    /// Accepts a message only if it was asked for. Anything else is news about flags, which nobody needs.
    private func receive(_ message: FetchedMessage, in response: Response) -> Action {
        if case .fetch(let uids, _, _) = current?.command, let uid = message.uid, uids.ranges.contains(where: { $0.contains(uid) }) {
            return .deliver(response)
        }
        // Its bytes were already handed on, for a message that they don't belong to.
        let hasHandedOn = message.sections.contains { if case .handedOn = $0.content { true } else { false } }
        return hasHandedOn ? .close(.protocolViolation) : .wait
    }

    private mutating func finish(_ running: Running, _ status: Status, in response: Response) -> Action {
        current = nil
        let isOK = status.condition == .ok
        var result = CommandResult(
            condition: isOK ? .ok : status.condition == .no ? .no : .bad, reason: status.code?.reason, serverText: response.text(status.text))
        switch running.command {
        case .login, .authenticate:
            guard isOK else { break }
            state = .authenticated
            capabilities = running.capabilities
            if case .capabilities(let names)? = status.code { capabilities = Capabilities(names, in: response) }
        case .examine(let name):
            guard isOK else { break }
            // Without it, UIDs can't be trusted from one connection to the next.
            guard let uidValidity = running.uidValidity, uidValidity > 0, let count = running.messageCount else {
                result.condition = .unusableFolder
                break
            }
            state = .open(Folder(name: name, uidValidity: uidValidity, uidNext: running.uidNext, messageCount: count))
        case .unselect:
            if isOK { state = .authenticated }
        case .logout:
            end()
        case .capability, .noop, .enableUTF8, .list, .status, .search, .fetch:
            break
        }
        return .finished(result)
    }

    /// What the server says during a login may be about the time before it or after it. It counts once
    /// the login succeeded, and is asked for again if it said nothing.
    private mutating func learn(_ capabilities: Capabilities) {
        switch current?.command {
        case .login, .authenticate: current?.capabilities = capabilities
        default: self.capabilities = capabilities
        }
    }

    private mutating func updateFolder(_ change: (inout Folder) -> Void) {
        guard case .open(var folder) = state else { return }
        change(&folder)
        state = .open(folder)
    }
}

/// What a server says it can do.
package struct Capabilities: Sendable, Equatable {
    private let names: Set<String>

    init(_ views: [ByteView], in response: Response) { names = Set(views.map { response.text($0).uppercased() }) }

    package func has(_ name: String) -> Bool { names.contains(name.uppercased()) }
}

/// How a command ended.
package struct CommandResult: Sendable, Equatable {
    package enum Condition: Sendable, Equatable {
        case ok
        /// The server didn't do it.
        case no
        /// The server didn't understand it.
        case bad
        /// The folder was opened, but the server doesn't say how to keep track of its messages.
        case unusableFolder
    }

    package internal(set) var condition: Condition
    package let reason: FailureReason?
    /// The server's own words. For the owner only, never for an agent: it is text from outside.
    package let serverText: String
}

/// Why the server said no, as far as it matters here.
package enum FailureReason: Sendable, Equatable {
    /// Wrong password, or a login that isn't allowed or has expired.
    case login
    case noPermission
    case notFound
    /// A problem at the server that may pass.
    case temporary
    case other
}

extension Status.Code {
    var reason: FailureReason {
        switch self {
        case .authenticationFailed, .authorizationFailed, .expired, .privacyRequired, .contactAdmin: .login
        case .noPermission: .noPermission
        case .nonexistent, .tryCreate: .notFound
        case .unavailable, .inUse, .serverBug, .limit: .temporary
        default: .other
        }
    }
}

/// Why a command wasn't sent.
package enum CommandRefusal: Error, Sendable, Equatable {
    /// Another command is running.
    case busy
    case wrongState
    case notSecure
    case notSupported
    /// The folder's messages have new UIDs, so the ones given may mean other messages.
    case folderRebuilt
}

/// Why a connection ended. Holds no text from the server.
package enum SessionError: Error, Sendable, Equatable {
    package enum Retry: Sendable, Equatable {
        /// On a new connection.
        case now
        /// After a while.
        case later
        /// Not without a change by the owner.
        case never
    }

    /// The server said goodbye.
    case closedByServer(FailureReason?)
    case connectionLost
    case timedOut
    case cancelled
    case notSecure
    case unreadable(ResponseError)
    /// The server sent something that doesn't fit the conversation.
    case protocolViolation
    /// The open folder's messages got new UIDs.
    case folderRebuilt
    /// It ended before.
    case closed

    /// Whether to try again. Every command here only reads, so repeating one does no harm.
    package var retry: Retry {
        switch self {
        case .connectionLost, .closed, .folderRebuilt: .now
        case .timedOut: .later
        case .closedByServer(let reason): reason == .login ? .never : .later
        case .cancelled, .notSecure, .unreadable, .protocolViolation: .never
        }
    }
}
