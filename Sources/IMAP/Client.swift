package import HTTPCore
package import MailTransport

/// One IMAP connection in use: a ``Session`` with the reading and writing around it.
///
/// It isn't `Sendable`, so one task uses it at a time.
package final class Client<Transport: ByteStreamTransport, C: Clock> where C.Duration == Duration {
    package struct Timeouts: Sendable {
        /// Longest wait for the server to send anything.
        package var silence: Duration = .seconds(60)
        /// Longest time for one command.
        package var command: Duration = .seconds(300)
        /// Longest wait for the answer to a change. Giving up early is what makes a change uncertain.
        package var change: Duration = .seconds(300)
        /// Longest time to send a whole draft.
        package var draft: Duration = .seconds(30 * 60)

        package init() {}
    }

    /// Part of the answer to a command.
    package enum Delivery {
        case response(Response)
        /// The bytes of a body section follow. Don't use them before the ``FetchedMessage`` they belong to
        /// arrives: only that says for certain which message they are from.
        case sectionStart(size: Int)
        /// Valid until the function returns.
        case sectionPiece(ByteView, in: ByteBuffer)
    }

    private let input: MailInput<Transport, C>
    private let output: MailOutput<Transport, C>
    private let clock: C
    private let timeouts: Timeouts
    private var reader: ResponseReader
    package private(set) var session: Session

    /// Use it inside `MailConnection.run`, which allows only TLS.
    package init(
        input: MailInput<Transport, C>, output: MailOutput<Transport, C>, clock: C,
        limits: ResponseLimits = ResponseLimits(), timeouts: Timeouts = Timeouts()
    ) {
        self.input = input
        self.output = output
        self.clock = clock
        self.timeouts = timeouts
        reader = ResponseReader(limits: limits)
        session = Session(isSecure: true)
    }

    /// Waits for the greeting and logs in. Returns the result of the login.
    ///
    /// Asks for capabilities only when the server didn't give them by itself.
    package nonisolated(nonsending) func logIn(_ credentials: Credentials) async throws -> CommandResult {
        _ = try await exchange(.wait) { _ in }
        if session.capabilities == nil { _ = try await perform(.capability) }
        let hasPlain = session.capabilities?.has("AUTH=PLAIN") == true
        let result = try await perform(hasPlain ? .authenticate(credentials) : .login(credentials))
        if result.condition == .ok, session.capabilities == nil { _ = try await perform(.capability) }
        return result
    }

    /// Runs a command, giving each part of its answer to `receive`.
    ///
    /// Throws ``CommandRefusal`` if the command wasn't sent, and ``SessionError`` if the connection
    /// ended. If `receive` throws, the rest of the answer is still to come, so close the connection.
    package nonisolated(nonsending) func perform(
        _ command: Command, _ receive: nonisolated(nonsending) (Delivery) async throws -> Void = { _ in }
    ) async throws -> CommandResult {
        guard let result = try await exchange(session.handle(.command(command)), receive) else { throw SessionError.protocolViolation }
        return result
    }

    /// Waits with `IDLE` until the server says that the open folder has other messages, or `duration` passed.
    ///
    /// Two timers run meanwhile: one for ending it, and one for a server that doesn't answer then.
    ///
    /// - Parameter seen: ``Session/arrivals`` at the time that is compared with. It returns at once if there were
    ///   more since then.
    package nonisolated(nonsending) func idle(for duration: Duration, unlessAfter seen: Int) async throws -> CommandResult {
        let end = clock.now.advanced(by: duration)
        var action = session.handle(.command(.idle))
        while !session.isIdling {
            if let result = try await step(action) { return result }
            action = session.handle(try await nextEvent(before: end.advanced(by: timeouts.silence), timeouts.silence) { _ in })
        }
        let (result, isEnded) = try await output.send(ByteBuffer("DONE\r\n"), at: end, timeout: timeouts.silence) { hasSent -> CommandResult? in
            while session.arrivals == seen {
                let event = try await nextEvent(before: end.advanced(by: timeouts.silence), duration + timeouts.silence) { _ in }
                // The server's answer to that may be what came.
                if hasSent(), session.isIdling { _ = session.handle(.endIdle) }
                switch session.handle(event) {
                case .finished(let result): return result
                case .close(let error): throw error
                default: break
                }
            }
            return nil
        }
        if let result { return result }
        action = .wait
        if session.isIdling {
            action = session.handle(.endIdle)
            if isEnded { action = .wait }
        }
        while true {
            if let result = try await step(action) { return result }
            action = session.handle(try await nextEvent(before: clock.now.advanced(by: timeouts.command), timeouts.silence) { _ in })
        }
    }

    /// Does what an action during ``idle(for:unlessAfter:)`` asks for, and returns the result if it is done.
    private nonisolated(nonsending) func step(_ action: Session.Action) async throws -> CommandResult? {
        switch action {
        case .finished(let result): return result
        case .refuse(let refusal): throw refusal
        case .close(let error): throw error
        case .send(let bytes):
            do throws(MailSendError) {
                try await output.send(bytes, deadline: clock.now.advanced(by: timeouts.silence))
            } catch {
                if case .close(let error) = session.handle(.sendFailed(error)) { throw error }
            }
            return nil
        case .wait, .deliver, .ready, .sendContent: return nil
        }
    }

    // MARK: Changes

    /// How a ``ChangeCommand`` went.
    enum ChangeOutcome {
        /// The server answered.
        case finished(CommandResult)
        /// It wasn't sent.
        case refused(CommandRefusal)
        /// The connection ended without an answer. It is closed.
        case interrupted(SessionError)
        /// The draft's content wasn't right, or didn't come. The connection is closed.
        case badContent(ChangeResult.Reason)
    }

    /// Runs one command of a ``Changer``. After any outcome without an answer nothing more can be sent on
    /// this connection. `session.isHandedOver` says whether the server may have done it.
    nonisolated(nonsending) func perform(
        _ change: ChangeCommand, content: nonisolated(nonsending) () async throws -> ByteBuffer? = { nil }
    ) async -> ChangeOutcome {
        do {
            // Only a change waits longer.
            let limit = change.changesMail ? timeouts.change : timeouts.silence
            guard let result = try await exchange(session.start(change), silence: limit, limit: limit, content: content, { _ in }) else {
                throw SessionError.protocolViolation
            }
            return .finished(result)
        } catch let refusal as CommandRefusal {
            return .refused(refusal)
        } catch {
            // A command that stopped halfway must not be followed by anything.
            _ = session.handle(.failed(.connection(.connectionLost)))
            await output.abort()
            if let reason = error as? ChangeResult.Reason { return .badContent(reason) }
            return .interrupted(error as? SessionError ?? .connectionLost)
        }
    }

    /// Sends a draft's content in pieces, all but its last byte. Until that is sent, the server can't have
    /// the draft, because it counts the bytes.
    private nonisolated(nonsending) func sendContent(
        _ size: Int, _ nextChunk: nonisolated(nonsending) () async throws -> ByteBuffer?
    ) async throws -> Session.Action {
        var content = DraftContent(size: size)
        let end = clock.now.advanced(by: timeouts.draft)
        while true {
            let next: ByteBuffer?
            do { next = try await nextChunk() } catch { throw ChangeResult.Reason.draftUnavailable }
            guard clock.now < end else { return session.handle(.sendFailed(MailSendError(reason: .timedOut, delivery: .nothingSent))) }
            guard var chunk = next else { return session.handle(.contentEnds(try content.end())) }
            while !chunk.isEmpty {
                let piece = ByteView(offset: chunk.readerIndex, length: min(chunk.readableBytes, DraftContent.pieceSize))
                let bytes = try content.add(piece, in: chunk)
                chunk.moveReaderIndex(forwardBy: piece.length)
                guard !bytes.isEmpty else { continue }
                do throws(MailSendError) {
                    try await output.send(bytes, deadline: deadline(before: end))
                } catch {
                    return session.handle(.sendFailed(error))
                }
            }
        }
    }

    // MARK: Steps

    /// Does `first` and what follows from it. Returns `nil` when the greeting came.
    private nonisolated(nonsending) func exchange(
        _ first: Session.Action, silence: Duration? = nil, limit: Duration? = nil,
        content: nonisolated(nonsending) () async throws -> ByteBuffer? = { nil },
        _ receive: nonisolated(nonsending) (Delivery) async throws -> Void
    ) async throws -> CommandResult? {
        let limit = limit ?? timeouts.command
        let silence = silence ?? timeouts.silence
        var end = clock.now.advanced(by: limit)
        var action = first
        while true {
            switch action {
            case .ready: return nil
            case .finished(let result): return result
            case .refuse(let refusal): throw refusal
            case .close(let error): throw error
            case .send(let bytes):
                do throws(MailSendError) {
                    try await output.send(bytes, deadline: deadline(before: end, silence))
                } catch {
                    action = session.handle(.sendFailed(error))
                    continue
                }
            case .sendContent:
                guard let size = session.draftSize else { throw SessionError.protocolViolation }
                action = try await sendContent(size, content)
                end = clock.now.advanced(by: limit)
                continue
            case .deliver(let response): try await receive(.response(response))
            case .wait: break
            }
            action = session.handle(try await nextEvent(before: end, silence, receive))
        }
    }

    /// Reads up to the next complete response, handing on body sections on the way.
    private nonisolated(nonsending) func nextEvent(
        before end: C.Instant, _ silence: Duration, _ receive: nonisolated(nonsending) (Delivery) async throws -> Void
    ) async throws -> Session.Event {
        while true {
            let next: ResponseReader.Output?
            do throws(ResponseError) { next = try reader.next() } catch { return .failed(.unreadable(error)) }
            switch next {
            case .response(let response)?: return .response(response)
            case .sectionStart(_, let size)?: try await receive(.sectionStart(size: size))
            case .sectionPiece(let view)?: try await receive(.sectionPiece(view, in: reader.buffer))
            case nil:
                let deadline = deadline(before: end, silence)
                let count: Int
                do throws(MailConnectionError) {
                    count = try await reader.fill { [input] (buffer, room) async throws(MailConnectionError) in
                        try await input.receive(into: &buffer, maxLength: room, deadline: deadline)
                    }
                } catch { return .failed(.connection(error)) }
                if count == 0 { return .ended }
            }
        }
    }

    private func deadline(before end: C.Instant, _ silence: Duration? = nil) -> C.Instant {
        min(end, clock.now.advanced(by: silence ?? timeouts.silence))
    }
}
