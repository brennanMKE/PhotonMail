/// A command that needs no mail account. It shows that the way through the mail system works.
package struct TestCommand: MailCommand {
    package let text: String
    package var isRead: Bool { true }
    package var byteCount: Int { text.utf8.count }

    package init(text: String) { self.text = text }
}

package struct TestReply: MailReply {
    package let text: String
    package var byteCount: Int { text.utf8.count }

    package init(text: String) { self.text = text }
}

/// Answers a test command with its own text.
struct EchoWorker: MailWorker {
    func perform(_ command: TestCommand, as id: OperationID, for agent: Agent) async throws(MailWorkError) -> TestReply {
        TestReply(text: command.text)
    }
}

extension AccountID {
    /// The account that test commands go to.
    package static let test = AccountID("test")
}
