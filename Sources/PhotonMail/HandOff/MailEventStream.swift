import HTTPCore

/// An agent's end of its event stream. One task reads it.
///
/// A stream that falls behind by its whole buffer is ended. What it missed can be fetched by
/// operation ID.
package final class MailEventStream<Reply: MailReply>: Sendable {
    private let subscriber: Subscriber<Reply>

    init(_ subscriber: Subscriber<Reply>) { self.subscriber = subscriber }

    deinit { subscriber.end() }

    /// The next event, or `nil` when the stream has ended or the task is cancelled.
    package func next() async -> MailEvent<Reply>? { await subscriber.events.next() }

    /// Tells the mail system that nobody reads this any more. Call it as soon as the connection is
    /// gone; dropping the last reference does the same.
    package func leave() { subscriber.end() }
}

/// What a stream's two ends share: its own bounded queue, and a signal that it ended.
struct Subscriber<Reply: MailReply>: Sendable {
    let agent: Agent
    let events: BoundedAsyncQueue<MailEvent<Reply>>
    /// Never carries anything: finishing it wakes the account's task. Leaving can't be a command,
    /// because the account's queue may be full.
    private let ended = BoundedAsyncQueue<Void>(capacity: 1)

    init(agent: Agent, buffer: Int) {
        self.agent = agent
        events = BoundedAsyncQueue(capacity: buffer)
    }

    func end() {
        events.finish()
        ended.finish()
    }

    func waitUntilEnded() async { _ = await ended.next() }
}
