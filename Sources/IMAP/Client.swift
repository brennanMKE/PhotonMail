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

    /// Does `first` and what follows from it. Returns `nil` when the greeting came.
    private nonisolated(nonsending) func exchange(
        _ first: Session.Action, _ receive: nonisolated(nonsending) (Delivery) async throws -> Void
    ) async throws -> CommandResult? {
        let end = clock.now.advanced(by: timeouts.command)
        var action = first
        while true {
            switch action {
            case .ready: return nil
            case .finished(let result): return result
            case .refuse(let refusal): throw refusal
            case .close(let error): throw error
            case .send(let bytes):
                do throws(MailSendError) {
                    try await output.send(bytes, deadline: deadline(before: end))
                } catch {
                    action = session.handle(.failed(.connection(error.reason)))
                    continue
                }
            case .deliver(let response): try await receive(.response(response))
            case .wait: break
            }
            action = session.handle(try await nextEvent(before: end, receive))
        }
    }

    /// Reads up to the next complete response, handing on body sections on the way.
    private nonisolated(nonsending) func nextEvent(
        before end: C.Instant, _ receive: nonisolated(nonsending) (Delivery) async throws -> Void
    ) async throws -> Session.Event {
        while true {
            let next: ResponseReader.Output?
            do throws(ResponseError) { next = try reader.next() } catch { return .failed(.unreadable(error)) }
            switch next {
            case .response(let response)?: return .response(response)
            case .sectionStart(_, let size)?: try await receive(.sectionStart(size: size))
            case .sectionPiece(let view)?: try await receive(.sectionPiece(view, in: reader.buffer))
            case nil:
                let deadline = deadline(before: end)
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

    private func deadline(before end: C.Instant) -> C.Instant { min(end, clock.now.advanced(by: timeouts.silence)) }
}
