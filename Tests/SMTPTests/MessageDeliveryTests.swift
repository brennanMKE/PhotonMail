import AuditLog
import Foundation
import HTTPCore
import MailCore
import MailTestSupport
import MailTransport
@testable import Outbox
import Policy
@testable import SMTP
import Synchronization
import Testing

/// The outbox and SMTP together: from an agent's message to what the server gets.
///
/// The role needs no approval, because only the outbox's own tests may play the owner.
@Suite(.timeLimit(.minutes(1))) struct MessageDeliveryTests {
    typealias Delivering = MessageDelivery<TestConnection.Client, ManualClock>

    final class Folder: Sendable {
        let path = FileManager.default.temporaryDirectory.path + "/delivery-\(UUID().uuidString)"
        init() throws {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        deinit { try? FileManager.default.removeItem(atPath: path) }
    }

    private let folder: Folder
    private let records = Records()

    final class Records: Sendable {
        private let list = Mutex<[AuditRecord.Result]>([])
        var results: [AuditRecord.Result] { list.withLock { $0 } }
        func add(_ record: AuditRecord) { list.withLock { $0.append(record.result) } }
    }

    init() throws { folder = try Folder() }

    /// - Parameter isAllowed: whether the agent's token is still valid.
    private func withOutbox(
        isAllowed: @escaping @Sendable () -> Bool = { true }, _ body: (MessageOutbox, SendLedger) async throws -> Void
    ) async throws {
        try await SendLedger.create(folder: folder.path)
        let ledger = SendLedger(folder: folder.path)
        let role = try Role(
            name: "support", account: AccountName("work"), actions: [.send], folders: .any, people: .anyone, age: .any,
            sending: SendLimits(
                recipients: .only(try ["bob@example.com", "cat@example.com", Self.longAddress].map { try .address($0) }), repliesOnly: false,
                approval: .never, recipientsPerHour: 100, recipientsPerDay: 100))
        let outbox = MessageOutbox(
            ledger: ledger, settings: .init(), clock: .system, write: { [records] (record) async throws(AuditLogError) in records.add(record) },
            authorize: { _ in isAllowed() ? SendAuthority(role: role, accountLimit: .standard) : nil })
        async let _ = ledger.run()
        try await body(outbox, ledger)
    }

    private static let longAddress = String(repeating: "x", count: 65) + "@example.com"

    private static func submission(_ number: Int, bcc: String = "cat@example.com") throws -> Submission {
        Submission(
            submitter: Submitter(agent: try .init("support"), tokenID: "1", account: try AccountName("work")),
            message: OutgoingMessage(
                from: try OutgoingMailbox(address: "ann@example.com"), to: [try OutgoingMailbox(address: "bob@example.com")],
                bcc: [try OutgoingMailbox(address: bcc)], subject: "Hi", text: ".dot\nbye",
                attachments: [try OutgoingAttachment(name: "a.txt", type: "text/plain", byteCount: 3)]),
            contents: [ByteBuffer(bytes: "abc".utf8)],
            stamp: try MessageStamp(secondsSinceEpoch: 0, messageID: MessageID("<\(number)@example.com>"), boundary: "=_b"),
            operation: SubmittedOperation(id: .random(in: 0 ... .max), content: .zero, submitted: 0))
    }

    private static func ready(_ submission: Submission, in outbox: MessageOutbox) async throws -> OutboxID {
        let (id, status) = try await outbox.submit(submission)
        let item = try #require(outbox.items().first { $0.id == id })
        #expect(status == .ready && item.status == .ready)
        #expect(item.preview.bcc.count == 1 && item.preview.attachments.map(\.name) == ["a.txt"])
        return id
    }

    /// The message as SMTP must send it, with its dots doubled.
    private static func lines(_ number: Int) -> [String] {
        ["Date: Thu, 01 Jan 1970 00:00:00 +0000", "From: ann@example.com", "To: bob@example.com", "Subject: Hi", "Message-ID: <\(number)@example.com>",
         "MIME-Version: 1.0", "Content-Type: multipart/mixed; boundary=\"=_b\"", "", "--=_b", "Content-Type: text/plain; charset=utf-8",
         "Content-Transfer-Encoding: 7bit", "", "..dot", "bye", "", "--=_b", "Content-Type: text/plain", "Content-Transfer-Encoding: base64",
         "Content-Disposition: attachment; filename=\"a.txt\"", "", "YWJj", "--=_b--"]
    }

    private static let replies = [
        "220 ready", "250-mail\r\n250 AUTH PLAIN", "235 in", "250 ok", "250 ok", "250 ok", "354 go", "250 2.0.0 queued",
    ]
    private static let commands = [
        SubmissionTests.commands[0], SubmissionTests.commands[1], "MAIL FROM:<ann@example.com>", "RCPT TO:<bob@example.com>",
        "RCPT TO:<cat@example.com>", "DATA",
    ]
    private static func conversation(_ number: Int) -> String { (commands + lines(number) + ["."]).map { $0 + "\r\n" }.joined() }

    /// A server that has said `count` replies already and then closes. Returns what it got.
    private func send(
        _ id: OutboxID, from outbox: MessageOutbox, replies count: Int = replies.count, on connection: TestConnection = TestConnection()
    ) async throws -> (report: MessageOutbox.SendReport, result: SubmissionResult?, sent: String) {
        for reply in Self.replies.prefix(count) { try await connection.server.send(ByteBuffer(bytes: (reply + "\r\n").utf8), endOfStream: false) }
        try await connection.server.send(ByteBuffer(), endOfStream: true)
        let clock = ManualClock()
        let (report, result) = try await MailConnection.run(over: connection.client, clock: clock) { input, output in
            let delivery = Delivering(input: input, output: output, clock: clock, credentials: CommandTests.credentials)
            return (try await outbox.send(id, through: delivery), delivery.result)
        }
        return (report, result, Self.sent(on: connection))
    }

    private static func sent(on connection: TestConnection) -> String {
        let bytes = connection.client.base.base.sentBytes
        return bytes.readableView.string(in: bytes)
    }

    @Test func theServerGetsWhatWasSubmitted() async throws {
        try await withOutbox { outbox, ledger in
            let id = try await Self.ready(try Self.submission(1), in: outbox)
            let (report, result, sent) = try await send(id, from: outbox)
            #expect(report == .init(delivery: .sent, heldBack: nil, isRecorded: true))
            guard case .accepted(let reply)? = result else { Issue.record("\(String(describing: result))"); return }
            #expect(reply.code == 250)
            #expect(sent == Self.conversation(1) + "QUIT\r\n")
            let status = try await ledger.status()
            #expect(status == LedgerStatus(stop: nil, countedToday: 2, unknown: []))
            #expect(records.results == [.allowed, .allowed, .done])
        }
    }

    /// The connection ends after each number of replies. Only after the final dot is it unknown, and then
    /// the same message never goes out again.
    @Test func theConnectionBreaksAtEveryStep() async throws {
        try await withOutbox { outbox, ledger in
            for count in 0..<Self.replies.count {
                let submission = try Self.submission(count)
                let (report, _, sent) = try await send(try await Self.ready(submission, in: outbox), from: outbox, replies: count)
                #expect(outbox.items().isEmpty)
                let again = await refusal(of: submission, in: outbox)
                if count == Self.replies.count - 1 {
                    #expect(report.delivery == .unknown)
                    #expect(records.results.last == .refused(.alreadyTried))
                    #expect(sent == Self.conversation(count))
                    #expect(again == .ledger(.repeated(.unknown, submitted: 0)))
                    // The same bytes from another command.
                    let same = await refusal(of: try Self.submission(count), in: outbox)
                    #expect(same == .ledger(.alreadyTried(.unknown)))
                } else {
                    #expect(report.delivery == .notSent(.serverUnavailable))
                    #expect(!sent.contains("\r\n.\r\n"))
                    // The agent may ask again. That a new approval is needed then is in `MessageOutboxTests`.
                    #expect(again == nil)
                    #expect(outbox.items().count == 1)
                    for item in outbox.items() { _ = try await outbox.reject(item.id, by: nil) }
                }
            }
            let status = try await ledger.status()
            #expect(status.unknown.count == 1)
        }
    }

    /// The connection breaks after every possible number of bytes.
    @Test func sendingBreaksAtEveryByte() async throws {
        let total = Self.conversation(1000).utf8.count
        try await withOutbox { outbox, _ in
            // The beginning is like in `SubmissionTests`. More would go over the limit for a day.
            for (index, count) in ((total - 20)...total).enumerated() {
                let connection = TestConnection()
                connection.client.failSending(afterBytes: count)
                let id = try await Self.ready(try Self.submission(1000 + index), in: outbox)
                let (report, _, sent) = try await send(id, from: outbox, on: connection)
                #expect(sent.utf8.count == count)
                #expect(report.delivery == (count == total ? .sent : count < total - 3 ? .notSent(.serverUnavailable) : .unknown), "\(count) of \(total)")
            }
        }
    }

    private func refusal(of submission: Submission, in outbox: MessageOutbox) async -> OutboxRefusal? {
        do throws(OutboxRefusal) { _ = try await outbox.submit(submission) } catch { return error }
        return nil
    }

    /// The token is revoked when the whole message is out, but not its final dot.
    @Test func nothingIsSentIfTheAnswerChangesBeforeTheDot() async throws {
        let connection = TestConnection()
        let end = "--=_b--\r\n"
        try await withOutbox(isAllowed: { !Self.sent(on: connection).contains(end) }) { outbox, _ in
            let id = try await Self.ready(try Self.submission(1), in: outbox)
            let (report, result, sent) = try await send(id, from: outbox, on: connection)
            #expect(report == .init(delivery: .notSent(.heldBack), heldBack: .notAuthorized, isRecorded: true))
            #expect(result == .notSent(.init(reason: .heldBack, reply: nil)))
            #expect(sent == String(decoding: Self.conversation(1).utf8.dropLast(3), as: UTF8.self))
            #expect(connection.client.base.base.isClosed)
            #expect(records.results.last == .failed(.tokenRevoked))
        }
    }

    /// Tries a second connection when the first one is done.
    private final class Stubborn: MessageSender {
        let first: Delivering, second: Delivering
        init(_ first: Delivering, _ second: Delivering) { (self.first, self.second) = (first, second) }

        nonisolated(nonsending) func send(_ message: borrowing ApprovedMessage) async -> Delivery {
            let one = await first.send(message)
            #expect(one == .notSent(.serverUnavailable))
            let repeated = await first.send(message)
            #expect(repeated == .unknown)
            return await second.send(message)
        }
        nonisolated(nonsending) func quit() async { await second.quit() }
    }

    @Test func aMessageCannotBeHandedOverTwice() async throws {
        try await withOutbox { outbox, _ in
            let id = try await Self.ready(try Self.submission(1), in: outbox)
            let broken = TestConnection(), good = TestConnection(), clock = ManualClock()
            try await broken.server.send(ByteBuffer(), endOfStream: true)
            for reply in Self.replies { try await good.server.send(ByteBuffer(bytes: (reply + "\r\n").utf8), endOfStream: false) }
            let report = try await MailConnection.run(over: broken.client, clock: clock) { input, output in
                let first = Delivering(input: input, output: output, clock: clock, credentials: CommandTests.credentials)
                return try await MailConnection.run(over: good.client, clock: clock) { input, output in
                    let second = Delivering(input: input, output: output, clock: clock, credentials: CommandTests.credentials)
                    let report = try await outbox.send(id, through: Stubborn(first, second))
                    #expect(second.result == .uncertain(.init(reason: .alreadyTaken, reply: nil)))
                    return report
                }
            }
            #expect(report.delivery == .unknown)
            #expect(Self.sent(on: good).isEmpty)
        }
    }

    @Test func aConnectionTakesOneMessage() async throws {
        try await withOutbox { outbox, _ in
            let one = try await Self.ready(try Self.submission(1), in: outbox)
            let two = try await Self.ready(try Self.submission(2), in: outbox)
            let connection = TestConnection(), clock = ManualClock()
            for reply in Self.replies { try await connection.server.send(ByteBuffer(bytes: (reply + "\r\n").utf8), endOfStream: false) }
            try await connection.server.send(ByteBuffer(), endOfStream: true)
            let deliveries = try await MailConnection.run(over: connection.client, clock: clock) { input, output in
                let delivery = Delivering(input: input, output: output, clock: clock, credentials: CommandTests.credentials)
                let first = try await outbox.send(one, through: delivery).delivery
                return [first, try await outbox.send(two, through: delivery).delivery]
            }
            #expect(deliveries == [.sent, .unknown])
            #expect(Self.sent(on: connection) == Self.conversation(1) + "QUIT\r\n")
        }
    }

    @Test func anAddressThatSMTPCannotSayStopsBeforeTheLogin() async throws {
        try await withOutbox { outbox, _ in
            let id = try await Self.ready(try Self.submission(1, bcc: Self.longAddress), in: outbox)
            let (report, result, sent) = try await send(id, from: outbox)
            #expect(report.delivery == .notSent(.badMessage))
            #expect(result == .notSent(.init(reason: .badEnvelope(.badRecipient(index: 1)), reply: nil)))
            #expect(sent.isEmpty)
        }
    }

    @Test func eachResultHasOneMeaning() {
        func notSent(_ reason: SubmissionResult.Reason) -> Delivery { Delivery(.notSent(.init(reason: reason, reply: nil))) }
        #expect(notSent(.refused(.message, isTemporary: true)) == .notSent(.serverRefused))
        #expect(notSent(.notSupported(.login)) == .notSent(.serverRefused))
        #expect(notSent(.badMessage(.nul)) == .notSent(.badMessage))
        #expect(notSent(.messageUnavailable) == .notSent(.badMessage))
        #expect(notSent(.interrupted(.connection(.cancelled))) == .notSent(.serverUnavailable))
        #expect(notSent(.heldBack) == .notSent(.heldBack))
        for reason: SubmissionResult.Interruption in [.connection(.timedOut), .unexpectedReply, .stillRunning, .alreadyTaken] {
            #expect(Delivery(.uncertain(.init(reason: reason, reply: nil))) == .unknown)
        }
    }
}
