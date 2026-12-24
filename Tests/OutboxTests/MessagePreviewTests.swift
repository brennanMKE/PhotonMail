import AuditLog
import Foundation
import HTTPCore
import MailCore
@testable import Outbox
import Policy
import Testing

@Suite(.timeLimit(.minutes(1))) struct MessagePreviewTests {
    private func address(_ text: String) throws -> EmailAddress { try mailbox(text).address }

    private func finished(_ message: OutgoingMessage, _ contents: [ByteBuffer] = []) async throws -> (FinalMessage, Bool) {
        let writer = try MessageWriter(message, stamp: try makeStamp(1))
        return (try await FinalMessage(writer, contents: contents), writer.textHasInvisibleCharacters)
    }

    private func preview(_ message: OutgoingMessage, _ contents: [ByteBuffer] = [], _ composition: Composition = .new) async throws -> MessagePreview {
        let (final, isHidden) = try await finished(message, contents)
        return try await MessagePreview(final, composition: composition, hasHiddenCharacters: isHidden)
    }

    private func made(_ text: String, to recipients: [String] = ["bob@example.com"]) async throws -> FinalMessage {
        await FinalMessage(
            sender: try address("ann@example.com"), recipients: try recipients.map(address), bytes: ByteBuffer(bytes: text.utf8))
    }

    // MARK: What the owner sees

    @Test func everythingIsShown() async throws {
        let contents = [ByteBuffer(bytes: (0..<200_000).map { UInt8(truncatingIfNeeded: $0) }), ByteBuffer(), ByteBuffer(bytes: "a note".utf8)]
        let text = "Grüße, \"Bob\"\n\n.\n" + String(repeating: "long ", count: 40) + "=_\nend"
        let message = OutgoingMessage(
            from: try mailbox("ann@example.com", name: "Änn, \"A\""), to: [try mailbox("bob@example.com", name: "Bob"), try mailbox("cat@example.com")],
            cc: [try mailbox("Dan@EXAMPLE.com", name: "日本")], bcc: [try mailbox("eve@example.com", name: "Eve"), try mailbox("finn@example.com")],
            subject: "Prüfung =?utf-8?q?no?= 😀",  text: text,
            attachments: [
                try OutgoingAttachment(name: "Übersicht 1.pdf", type: "application/pdf", byteCount: 200_000),
                try OutgoingAttachment(name: "empty.bin", type: "application/octet-stream", byteCount: 0),
                try OutgoingAttachment(name: "note.txt", type: "text/plain", byteCount: 6),
            ])
        let shown = try await preview(message, contents)
        #expect(shown.from == .init(name: "Änn, \"A\"", address: try address("ann@example.com")))
        #expect(shown.to == [.init(name: "Bob", address: try address("bob@example.com")), .init(name: nil, address: try address("cat@example.com"))])
        #expect(shown.cc == [.init(name: "日本", address: try address("Dan@example.com"))])
        #expect(shown.bcc == [try address("eve@example.com"), try address("finn@example.com")])
        #expect(shown.subject == message.subject)
        #expect(shown.text == text.replacingOccurrences(of: "\n", with: "\r\n") + "\r\n")
        #expect(shown.attachments == [
            .init(name: "Übersicht 1.pdf", type: "application/pdf", byteCount: 200_000),
            .init(name: "empty.bin", type: "application/octet-stream", byteCount: 0), .init(name: "note.txt", type: "text/plain", byteCount: 6),
        ])
        #expect(shown.warnings.isEmpty)
    }

    @Test func onlyBccAndHiddenCharacters() async throws {
        let shown = try await preview(OutgoingMessage(
            from: try mailbox("ann@example.com"), bcc: [try mailbox("eve@example.com")], subject: "", text: "a\u{202E}b"))
        #expect(shown.to.isEmpty && shown.cc.isEmpty)
        #expect(shown.bcc == [try address("eve@example.com")])
        #expect(shown.subject == "")
        #expect(shown.text == "a\u{202E}b\r\n")
        #expect(shown.warnings == [.hiddenCharacters])
    }

    @Test func printingShowsNothing() async throws {
        let shown = try await preview(makeSubmission(text: "secret plan").message)
        var printed = "\(shown) \(String(reflecting: shown))"
        dump(shown, to: &printed)
        #expect(!printed.contains("secret") && !printed.contains("bob") && !printed.contains("Message 1"))
    }

    private func field(_ addresses: String...) -> AddressField {
        AddressField(addresses.isEmpty ? [] : [ByteBuffer(bytes: addresses.joined(separator: ", ").utf8).withReadableSpan { AddressList(parsing: $0) }])
    }

    /// Bob wrote to Ann and Cat.
    @Test func aReplyToAnotherAddressIsPointedOut() async throws {
        let account = try AccountName("work"), folder = try FolderName("INBOX")
        func warnings(to: [String], replyTo: AddressField, from: AddressField? = nil) async throws -> [MessagePreview.Warning] {
            let facts = MessageFacts(
                account: account, folder: folder, from: from ?? field("Bob@example.com"), to: field("ann@example.com"), cc: field("cat@example.com"),
                received: 0)
            return try await preview(makeSubmission(to: to).message, [], .reply(to: facts, replyTo: replyTo)).warnings
        }
        #expect(try await warnings(to: ["bob@example.com", "cat@example.com"], replyTo: field()) == [])
        #expect(try await warnings(to: ["bob@example.com"], replyTo: field("eve@example.net")) == [])
        #expect(try await warnings(to: ["eve@example.net"], replyTo: field("eve@example.net")) == [.replyGoesTo([address("eve@example.net")])])
        #expect(try await warnings(to: ["bob@example.com", "eve@example.net"], replyTo: field()) == [.replyGoesTo([address("eve@example.net")])])
        // Somebody in Cc whom the Reply-To names.
        #expect(try await warnings(to: ["cat@example.com"], replyTo: field("cat@example.com")) == [.replyGoesTo([address("cat@example.com")])])
        #expect(try await warnings(to: ["bob@example.com"], replyTo: .unreadable) == [.replyIsUncertain])
        #expect(try await warnings(to: ["bob@example.com"], replyTo: field(), from: .unreadable) == [.replyIsUncertain])
    }

    // MARK: What our writer never makes

    private static let header = "From: ann@example.com\r\nTo: bob@example.com\r\nSubject: Hi\r\n"
    private static let type = "Content-Type: text/plain; charset=utf-8\r\n\r\nHello\r\n"

    private func warnings(_ text: String, to recipients: [String] = ["bob@example.com"]) async throws -> [MessagePreview.Warning]? {
        let message = try await made(text, to: recipients)
        do throws(OutboxRefusal) {
            return try await MessagePreview(message, composition: .new, hasHiddenCharacters: false).warnings
        } catch {
            #expect(error == .unreadable)
            return nil
        }
    }

    @Test func aReplyToInTheMessageIsPointedOut() async throws {
        #expect(try await warnings(Self.header + Self.type) == [])
        #expect(try await warnings(Self.header + "Reply-To: ann@example.com\r\n" + Self.type) == [])
        #expect(try await warnings(Self.header + "Reply-To: eve@example.net\r\n" + Self.type) == [.answersGoTo([address("eve@example.net")])])
    }

    @Test func whatDoesNotFitTheEnvelopeIsRefused() async throws {
        #expect(try await warnings(Self.header + Self.type, to: ["bob@example.com", "eve@example.net"]) == [])
        #expect(try await warnings(Self.header + Self.type, to: ["eve@example.net", "bob@example.com"]) == nil)
        for extra in ["Bcc: eve@example.net\r\n", "Sender: eve@example.net\r\n", "Subject: Other\r\n", "To: bob@example.com\r\n", "From: ann@example.com\r\n",
                      "Cc: eve@example.net\r\n", "Reply-To: a b c\r\n", "Reply-To : eve@example.net\r\n", "no field\r\n"] {
            #expect(try await warnings(Self.header + extra + Self.type) == nil, "\(extra)")
        }
        for body in ["Content-Type: text/html\r\n\r\n<b>\r\n", "Content-Type: application/pdf\r\n\r\nx\r\n", "Content-Type: text/plain; charset=x-odd\r\n\r\n\u{E9}\r\n",
                     "Content-Type: multipart/mixed; boundary=b\r\n\r\n--b\r\n\r\na\r\n--b\r\n\r\nb\r\n--b--\r\n",
                     "Content-Type: multipart/mixed; boundary=b\r\n\r\n--b\r\n\r\na\r\n"] {
            #expect(try await warnings(Self.header + body) == nil, "\(body)")
        }
        #expect(try await warnings(Self.header.replacingOccurrences(of: "ann@", with: "eve@") + Self.type) == nil)
    }

    // MARK: The hash

    @Test func theHashIsSHA256OfAFixedForm() async throws {
        func number(_ value: Int) -> [UInt8] { [0, 0, 0, 0, 0, 0, 0, UInt8(value)] }
        func part(_ text: String) -> [UInt8] { number(text.utf8.count) + text.utf8 }
        let input = Array("photonmail-message-1".utf8) + part("ann") + part("example.com") + number(2) + part("bob") + part("example.com")
            + part("Cat") + part("example.org") + part("the bytes")
        let message = try await made("the bytes", to: ["bob@example.com", "Cat@example.org"])
        #expect(message.digest == MessageDigest(SHA256.digest(input)))
    }

    /// The same characters, split between the parts in another way.
    @Test func differentMessagesHaveDifferentHashes() async throws {
        var digests: Set<MessageDigest> = []
        let messages = [
            ("x", ["bob@example.com"]), ("x", ["bob@example.com", "cat@example.com"]), ("x", ["cat@example.com", "bob@example.com"]),
            ("", ["bob@example.com"]), ("x", ["Bob@example.com"]), ("x", ["bo@example.com"]), ("bx", ["bo@example.com"]),
            ("example.comx", ["bob@example"]), ("mx", ["bob@example.co"]), ("x\0", ["bob@example.com"]),
        ]
        for (text, recipients) in messages { digests.insert(try await made(text, to: recipients).digest) }
        #expect(digests.count == messages.count)
    }

    @Test func piecesOfAnySizeGiveTheSameHash() async throws {
        for count in Array(0...200) + [65_535, 65_536, 65_537, 200_000] {
            let bytes = (0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31) }
            for size in [1, 63, 64, 65, 1000] where count <= 200 || size == 1000 {
                var hasher = MessageHasher()
                for start in stride(from: 0, to: count, by: size) { hasher.add(Array(bytes[start..<min(start + size, count)])) }
                #expect(hasher.finish() == SHA256.digest(bytes))
            }
        }
    }

    @Test func wrongContentsAreRefused() async throws {
        let world = try OutboxWorld()
        var message = makeSubmission().message
        message.attachments = [try OutgoingAttachment(name: "a.txt", type: "text/plain", byteCount: 3)]
        try await world.run { outbox, _ in
            for contents in [[], [ByteBuffer(bytes: [1, 2])], [ByteBuffer(bytes: [1, 2, 3, 4])]] {
                let error = await outbox.refusalOfSubmitting(
                    Submission(submitter: try makeSubmitter(), message: message, contents: contents, stamp: try makeStamp(1), operation: makeOperation()))
                #expect(error == .message(.attachmentSizeMismatch(index: 0)))
            }
        }
    }
}
