import HTTPCore
import MailTransport

/// How long to wait for one reply, or for one piece of the message to go out. The defaults are the
/// shortest that RFC 5321 section 4.5.3.2 recommends. Giving up early on the last one is what makes
/// a delivered message uncertain.
package struct SubmissionTimeouts: Sendable {
    package var reply: Duration = .seconds(5 * 60)
    /// For the reply to `DATA`.
    package var data: Duration = .seconds(2 * 60)
    package var bodyPiece: Duration = .seconds(3 * 60)
    /// For the reply after the final dot.
    package var result: Duration = .seconds(10 * 60)
    /// For `QUIT`, when the result is already known.
    package var quit: Duration = .seconds(10)

    package init() {}
}

/// Hands one message to a submission server: a ``Session`` with the reading and writing around it.
///
/// Use it inside `MailConnection.run`, which allows only TLS. One client sends one message, once. Only
/// ``MessageDelivery`` uses it, because outside this module nothing may be sent but approved messages.
///
/// It isn't `Sendable`, so one task uses it at a time.
final class Client<Transport: ByteStreamTransport, C: Clock> where C.Duration == Duration {
    /// Most bytes of the message in one write, before dots are added.
    static var pieceSize: Int { 16 * 1024 }

    private let input: MailInput<Transport, C>
    private let output: MailOutput<Transport, C>
    private let clock: C
    private let timeouts: SubmissionTimeouts
    private var reader = ReplyReader()
    private var session: Session
    private var hasStarted = false

    init(
        input: MailInput<Transport, C>, output: MailOutput<Transport, C>, clock: C,
        name: ClientName = .anonymous, credentials: Credentials, envelope: Envelope, timeouts: SubmissionTimeouts = SubmissionTimeouts()
    ) {
        self.input = input
        self.output = output
        self.clock = clock
        self.timeouts = timeouts
        session = Session(isSecure: true, name: name, credentials: credentials, envelope: envelope)
    }

    /// Logs in and hands over the message. ``SubmissionResult`` says what each result means.
    ///
    /// It doesn't throw, so that no result gets lost: a cancelled task gets a result too. It sends
    /// nothing when called again, and returns the first result.
    ///
    /// - Parameters:
    ///   - maySend: asked once, right before the final dot. If it is `false`, the connection is closed
    ///     without the dot, so the server discards the message.
    ///   - nextChunk: gives the message's bytes in order, in chunks of any size, and `nil` after
    ///     the last. It is first called when the server is ready for the message. If it throws, or if the
    ///     bytes aren't right, the connection is closed without the final dot and nothing is sent. The
    ///     timeouts don't cover the time it takes.
    nonisolated(nonsending) func submit(
        maySend: () -> Bool, _ nextChunk: nonisolated(nonsending) () async throws -> ByteBuffer?
    ) async -> SubmissionResult {
        guard !hasStarted else { return session.result ?? .uncertain(.init(reason: .stillRunning, reply: nil)) }
        hasStarted = true
        var chunk = ByteBuffer()
        var action = await receive()
        while true {
            switch action {
            case .send(let bytes):
                if let failure = await send(bytes, within: timeouts.reply) { action = failure } else { action = await receive() }
            case .readBody:
                action = await readBody(&chunk, maySend, nextChunk)
            case .sendBody(let bytes):
                if let failure = await send(bytes, within: timeouts.bodyPiece) {
                    action = failure
                } else {
                    action = await readBody(&chunk, maySend, nextChunk)
                }
            case .finished(let result):
                if !session.canQuit { await output.abort() }
                return result
            case .closed:
                // Only after `quit`, which needs a result first.
                return session.result ?? .uncertain(.init(reason: .stillRunning, reply: nil))
            }
        }
    }

    /// Says goodbye, if the connection still works. The result doesn't depend on it, so record that first.
    nonisolated(nonsending) func quit() async {
        guard session.result != nil, !reader.hasUnreadBytes, case .send(let bytes) = session.handle(.quit) else { return }
        let deadline = clock.now.advanced(by: timeouts.quit)
        do {
            try await output.send(bytes, deadline: deadline)
            _ = try await nextReply(before: deadline)
        } catch {}
    }

    // MARK: Steps

    /// Returns what to do instead if the bytes weren't sent.
    private nonisolated(nonsending) func send(_ bytes: ByteBuffer, within timeout: Duration) async -> Session.Action? {
        do throws(MailSendError) {
            try await output.send(bytes, deadline: clock.now.advanced(by: timeout))
            return nil
        } catch {
            return session.handle(.sendFailed(error))
        }
    }

    private nonisolated(nonsending) func readBody(
        _ chunk: inout ByteBuffer, _ maySend: () -> Bool, _ nextChunk: nonisolated(nonsending) () async throws -> ByteBuffer?
    ) async -> Session.Action {
        while chunk.isEmpty {
            do {
                guard let next = try await nextChunk() else { return session.handle(.bodyEnded(maySend: maySend())) }
                chunk = next
            } catch {
                return session.handle(.bodyUnavailable)
            }
        }
        let piece = ByteView(offset: chunk.readerIndex, length: min(chunk.readableBytes, Self.pieceSize))
        let action = session.handle(.body(piece, in: chunk))
        chunk.moveReaderIndex(forwardBy: piece.length)
        return action
    }

    /// Waits for one whole reply. The deadline is for all of it, so a slow server can't stretch it.
    private nonisolated(nonsending) func receive() async -> Session.Action {
        let timeout = switch session.step {
        case .data: timeouts.data
        case .message: timeouts.result
        default: timeouts.reply
        }
        let event: Session.Event
        do {
            event = try await nextReply(before: clock.now.advanced(by: timeout)).map { .reply($0) } ?? .ended
        } catch let error as ReplyError {
            event = .unreadable(error)
        } catch {
            event = .readFailed(error as? MailConnectionError ?? .connectionLost)
        }
        let action = session.handle(event)
        // What follows a reply too soon would pass for the reply to the next command.
        if session.result == nil, reader.hasUnreadBytes { return session.handle(.unexpectedBytes) }
        return action
    }

    /// Returns `nil` at the end of the stream.
    private nonisolated(nonsending) func nextReply(before deadline: C.Instant) async throws -> Reply? {
        while true {
            if let reply = try reader.next() { return reply }
            let count = try await reader.fill { [input] (buffer, room) async throws(MailConnectionError) in
                try await input.receive(into: &buffer, maxLength: room, deadline: deadline)
            }
            if count == 0 { return nil }
        }
    }
}
