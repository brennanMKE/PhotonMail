import HTTPCore
import MailTransport

/// The rules for handing one message to a submission server (RFC 6409), without the connection.
///
/// Give it what happens and do what it says. It sends one message at most and goes one way only:
/// greeting, `EHLO`, `AUTH`, `MAIL`, `RCPT` for each recipient, `DATA`, the message, `QUIT`. Every
/// command waits for the reply to the one before it, so `PIPELINING` isn't used.
///
/// ``SubmissionResult`` says when the result is certain.
struct Session: Sendable {
    enum Event: Sendable {
        case reply(Reply)
        /// More bytes came after a reply, before anything was sent that they could answer.
        case unexpectedBytes
        /// The server closed the connection.
        case ended
        case readFailed(MailConnectionError)
        case unreadable(ReplyError)
        /// The bytes of the last action weren't sent, or perhaps not.
        case sendFailed(MailSendError)
        /// The next piece of the message.
        case body(ByteView, in: ByteBuffer)
        /// Only the final dot is left. `maySend` says whether the message may still go out, asked just now.
        case bodyEnded(maySend: Bool)
        /// The rest of the message can't be had.
        case bodyUnavailable
        /// Say goodbye, once there is a result.
        case quit
    }

    enum Action: Sendable {
        /// Send these bytes, then wait for a reply. They can hold a password.
        case send(ByteBuffer)
        /// Get the next piece of the message.
        case readBody
        /// Send these bytes, then get the next piece.
        case sendBody(ByteBuffer)
        /// If ``Session/canQuit`` is false, close the connection now.
        case finished(SubmissionResult)
        /// Nothing is left to do.
        case closed
    }

    private enum State: Sendable {
        /// For a reply. In ``SubmissionResult/Step/message`` the final dot may be out.
        case waiting(SubmissionResult.Step)
        case sendingBody(BodyEncoder)
        case finished(SubmissionResult, canQuit: Bool)
    }

    private let isSecure: Bool
    private let name: ClientName
    private let credentials: Credentials
    private let envelope: Envelope
    private var state = State.waiting(.greeting)
    /// The second half of a long login.
    private var loginResponse: ByteBuffer?
    private var offersSize = false

    /// - Parameter isSecure: the connection uses TLS. Without it nothing is sent at all.
    init(isSecure: Bool, name: ClientName, credentials: Credentials, envelope: Envelope) {
        self.isSecure = isSecure
        self.name = name
        self.credentials = credentials
        self.envelope = envelope
    }

    var result: SubmissionResult? {
        if case .finished(let result, _) = state { result } else { nil }
    }

    /// There is a result, and the server is waiting for a command.
    var canQuit: Bool {
        if case .finished(_, true) = state { true } else { false }
    }

    /// The step whose reply is awaited.
    var step: SubmissionResult.Step? {
        if case .waiting(let step) = state { step } else { nil }
    }

    mutating func handle(_ event: Event) -> Action {
        if case .finished(let result, let canQuit) = state {
            guard case .quit = event else { return .finished(result) }
            state = .finished(result, canQuit: false)
            return canQuit ? .send(Command.quit.pieces[0]) : .closed
        }
        switch event {
        case .reply(let reply): return receive(reply)
        case .unexpectedBytes: return interrupt(.unexpectedReply)
        case .ended: return interrupt(.connection(.connectionLost))
        case .readFailed(let error): return interrupt(.connection(error))
        case .unreadable(let error): return interrupt(.unreadable(error))
        case .sendFailed(let error):
            // The one way back: the transport took nothing of the final dot.
            if case .waiting(.message) = state, error.delivery == .nothingSent {
                return refuse(.interrupted(.connection(error.reason)), canQuit: false)
            }
            return interrupt(.connection(error.reason))
        case .body(let piece, let source):
            guard case .sendingBody(var encoder) = state else { return interrupt(.unexpectedReply) }
            var output = ByteBuffer(capacity: piece.length + 16)
            do throws(BodyError) {
                try encoder.add(piece, in: source, to: &output)
            } catch { return refuse(.badMessage(error), canQuit: false) }
            state = .sendingBody(encoder)
            return .sendBody(output)
        case .bodyEnded(let maySend):
            guard case .sendingBody(let encoder) = state else { return interrupt(.unexpectedReply) }
            do throws(BodyError) { try encoder.finish() } catch { return refuse(.badMessage(error), canQuit: false) }
            guard maySend else { return refuse(.heldBack, canQuit: false) }
            state = .waiting(.message)
            return .send(ByteBuffer(".\r\n"))
        case .bodyUnavailable:
            guard case .sendingBody = state else { return interrupt(.unexpectedReply) }
            return refuse(.messageUnavailable, canQuit: false)
        case .quit:
            return interrupt(.connection(.cancelled))
        }
    }

    // MARK: Replies

    private mutating func receive(_ reply: Reply) -> Action {
        // While the message goes out, nothing reads.
        guard case .waiting(let step) = state else { return interrupt(.unexpectedReply, reply) }
        if (400..<600).contains(reply.code) {
            // After 421 the server closes the connection.
            return refuse(
                .refused(step, isTemporary: reply.code < 500), reply, canQuit: reply.code != 421 && step != .greeting)
        }
        switch (step, reply.code) {
        case (.greeting, 220):
            guard isSecure else { return interrupt(.connection(.notSecure)) }
            return send(.hello(name), .hello)
        case (.hello, 250):
            return logIn(Capabilities(reply))
        case (.login, 334):
            guard let response = loginResponse else { return interrupt(.unexpectedReply, reply) }
            loginResponse = nil
            return .send(response)
        case (.login, 235) where loginResponse == nil:
            return send(.sender(envelope.sender, size: offersSize ? envelope.size : nil, isUTF8: envelope.needsSMTPUTF8), .sender)
        case (.sender, 250):
            return send(.recipient(envelope.recipients[0]), .recipient(0))
        // 251: it will forward the mail, which is a success (RFC 5321 section 4.3.2).
        case (.recipient(let index), 250), (.recipient(let index), 251):
            let next = index + 1
            guard next < envelope.recipients.count else { return send(.data, .data) }
            return send(.recipient(envelope.recipients[next]), .recipient(next))
        case (.data, 354):
            state = .sendingBody(BodyEncoder(size: envelope.size, allowsUTF8: envelope.needsSMTPUTF8))
            return .readBody
        case (.message, 250):
            return finish(.accepted(ServerReply(reply)), canQuit: true)
        default:
            return interrupt(.unexpectedReply, reply)
        }
    }

    /// Checks what the message needs before the password or an address goes out.
    private mutating func logIn(_ capabilities: Capabilities) -> Action {
        guard capabilities.hasPlainLogin else { return refuse(.notSupported(.login), canQuit: true) }
        guard capabilities.hasUTF8 || !envelope.needsSMTPUTF8 else { return refuse(.notSupported(.utf8Addresses), canQuit: true) }
        if let limit = capabilities.sizeLimit, envelope.size > limit {
            return refuse(.notSupported(.size(limit: limit)), canQuit: true)
        }
        offersSize = capabilities.hasSize
        return send(.authenticate(credentials), .login)
    }

    private mutating func send(_ command: Command, _ step: SubmissionResult.Step) -> Action {
        let pieces = command.pieces
        state = .waiting(step)
        if pieces.count > 1 { loginResponse = pieces[1] }
        return .send(pieces[0])
    }

    // MARK: Endings

    private mutating func finish(_ result: SubmissionResult, canQuit: Bool) -> Action {
        state = .finished(result, canQuit: canQuit)
        loginResponse = nil
        return .finished(result)
    }

    /// Only for when it is certain that the server doesn't have the message.
    private mutating func refuse(_ reason: SubmissionResult.Reason, _ reply: Reply? = nil, canQuit: Bool) -> Action {
        finish(.notSent(.init(reason: reason, reply: reply.map(ServerReply.init))), canQuit: canQuit)
    }

    /// The conversation can't go on. This is where a result becomes uncertain.
    private mutating func interrupt(_ reason: SubmissionResult.Interruption, _ reply: Reply? = nil) -> Action {
        if case .waiting(.message) = state {
            return finish(.uncertain(.init(reason: reason, reply: reply.map(ServerReply.init))), canQuit: false)
        }
        return refuse(.interrupted(reason), reply, canQuit: false)
    }
}

/// What a server offers in its reply to `EHLO`, as far as it matters here.
struct Capabilities: Sendable, Equatable {
    var hasPlainLogin = false
    var hasUTF8 = false
    var hasSize = false
    /// `nil` if there is none, or if the server doesn't say.
    var sizeLimit: Int?

    init(_ reply: Reply) {
        // The first line is the server's name.
        for line in reply.lines.dropFirst() {
            let words = Self.words(of: line, in: reply.bytes)
            guard let name = words.first else { continue }
            if name.equalsCaseInsensitive("AUTH", in: reply.bytes) {
                if words.dropFirst().contains(where: { $0.equalsCaseInsensitive("PLAIN", in: reply.bytes) }) { hasPlainLogin = true }
            } else if name.equalsCaseInsensitive("SMTPUTF8", in: reply.bytes) {
                hasUTF8 = true
            } else if name.equalsCaseInsensitive("SIZE", in: reply.bytes) {
                hasSize = true
                // 0 means no fixed limit (RFC 1870 section 4).
                if words.count > 1, let limit = words[1].decimalValue(in: reply.bytes).flatMap({ Int(exactly: $0) }), limit > 0 {
                    sizeLimit = limit
                }
            }
        }
    }

    private static func words(of line: ByteView, in bytes: ByteBuffer) -> [ByteView] {
        var words: [ByteView] = []
        var start = line.offset
        for index in line.offset...line.endOffset where index == line.endOffset || bytes.byte(at: index) == 0x20 {
            if index > start { words.append(ByteView(offset: start, length: index - start)) }
            start = index + 1
        }
        return words
    }
}
