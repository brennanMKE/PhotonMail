package import HTTPCore
package import MailTransport
package import Outbox

/// Sends one approved message over one connection. **This is the only way to send mail.**
///
/// ```swift
/// try await MailConnection.run(over: transport, clock: clock) { input, output in
///     let delivery = MessageDelivery(input: input, output: output, clock: clock, credentials: credentials)
///     return try await outbox.send(id, through: delivery)
/// }
/// ```
///
/// It isn't `Sendable`, so one task uses it at a time.
package final class MessageDelivery<Transport: ByteStreamTransport, C: Clock>: MessageSender where C.Duration == Duration {
    private let input: MailInput<Transport, C>
    private let output: MailOutput<Transport, C>
    private let clock: C
    private let name: ClientName
    private let credentials: Credentials
    private let timeouts: SubmissionTimeouts
    private var client: Client<Transport, C>?

    /// The result in detail, with the server's words. For the owner.
    package private(set) var result: SubmissionResult?

    package init(
        input: MailInput<Transport, C>, output: MailOutput<Transport, C>, clock: C, name: ClientName = .anonymous,
        credentials: Credentials, timeouts: SubmissionTimeouts = SubmissionTimeouts()
    ) {
        self.input = input
        self.output = output
        self.clock = clock
        self.name = name
        self.credentials = credentials
        self.timeouts = timeouts
    }

    package nonisolated(nonsending) func send(_ message: borrowing ApprovedMessage) async -> Delivery {
        // One connection sends one message, and nothing is written for a second one.
        guard client == nil, result == nil else { return .unknown }
        guard let content = message.take() else {
            result = .uncertain(.init(reason: .alreadyTaken, reply: nil))
            return .unknown
        }
        let result: SubmissionResult
        do throws(EnvelopeError) {
            let envelope = try Envelope(sender: content.sender, recipients: content.recipients, size: content.bytes.readableBytes)
            let client = Client(
                input: input, output: output, clock: clock, name: name, credentials: credentials, envelope: envelope,
                timeouts: timeouts)
            self.client = client
            var bytes: ByteBuffer? = content.bytes
            result = await client.submit(maySend: { message.maySend }) { bytes.take() }
        } catch {
            result = .notSent(.init(reason: .badEnvelope(error), reply: nil))
        }
        self.result = result
        return Delivery(result)
    }

    package nonisolated(nonsending) func quit() async { await client?.quit() }
}

extension Delivery {
    init(_ result: SubmissionResult) {
        self = switch result {
        case .accepted: .sent
        case .uncertain: .unknown
        case .notSent(let failure):
            switch failure.reason {
            case .heldBack: .notSent(.heldBack)
            case .refused, .notSupported: .notSent(.serverRefused)
            case .badMessage, .badEnvelope, .messageUnavailable: .notSent(.badMessage)
            case .interrupted: .notSent(.serverUnavailable)
            }
        }
    }
}
