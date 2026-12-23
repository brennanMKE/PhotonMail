import HTTPCore
import MailCore
import MailTestSupport
import Testing

/// Fixed values, and helpers that read a message back with our own parsers.
private enum Sample {
    static let boundary = "=_b1"

    static func stamp(_ boundary: String = boundary) throws -> MessageStamp {
        try MessageStamp(secondsSinceEpoch: 1_798_020_000, messageID: MessageID("<m1@example.com>"), boundary: boundary)
    }

    static func message(
        name: String? = nil, subject: String = "Hello", text: String = "Hi\n",
        attachments: [OutgoingAttachment] = [], thread: ReplyThread? = nil
    ) throws -> OutgoingMessage {
        OutgoingMessage(
            from: try OutgoingMailbox(name: name, address: "ann@example.com"), to: [try OutgoingMailbox(address: "bob@example.org")],
            subject: subject, text: text, attachments: attachments, thread: thread)
    }

    /// The whole message, with each attachment's content cut into chunks of `chunk` bytes.
    static func bytes(_ message: OutgoingMessage, contents: [[UInt8]] = [], chunk: Int = 1000) throws -> [UInt8] {
        var writer = try MessageWriter(message, stamp: stamp())
        var output = ByteBuffer()
        var step = try writer.start(into: &output)
        while case .attachment(let index) = step {
            var rest = contents[index][...]
            while !rest.isEmpty {
                let before = output.readableBytes
                try ByteBuffer(bytes: rest.prefix(chunk)).withReadableSpan { span throws(MessageError) in try writer.write(span, into: &output) }
                #expect(output.readableBytes - before <= MessageWriter.maximumOutput(for: min(chunk, rest.count)))
                rest = rest.dropFirst(chunk)
            }
            step = try writer.endAttachment(into: &output)
        }
        #expect(output.readableBytes == writer.size)
        return output.withReadableSpan { span in span.indices.map { span[$0] } }
    }

    static func text(_ message: OutgoingMessage, contents: [[UInt8]] = []) throws -> String {
        String(decoding: try bytes(message, contents: contents), as: UTF8.self)
    }

    /// Splits at the first empty line and parses what is before it.
    static func parse(_ bytes: some Collection<UInt8>) throws -> (header: HeaderBlock, body: [UInt8]) {
        let bytes = Array(bytes)
        var end = 0
        while end + 4 <= bytes.count, Array(bytes[end..<end + 4]) != Array("\r\n\r\n".utf8) { end += 1 }
        try #require(end + 4 <= bytes.count)
        var reader = WireReader(limits: .init(lineLength: 998, blockSize: 0))
        var parser = HeaderParser()
        var rest = bytes[..<(end + 2)]
        while !rest.isEmpty {
            // The reader takes only what it has room for.
            let taken = ByteBuffer(bytes: rest).withReadableSpan { reader.append($0) }
            try #require(taken > 0)
            rest = rest.dropFirst(taken)
            while let line = try reader.nextLine() { _ = try parser.add(line, from: reader.buffer) }
        }
        #expect(parser.header.fields.allSatisfy { !$0.isMalformed && !$0.hasNUL && !$0.hasBareCR && !$0.hasBareLF })
        return (parser.header, Array(bytes[(end + 4)...]))
    }

    static func names(_ header: HeaderBlock) -> [String] { header.fields.map { $0.name.string(in: header.bytes) } }

    static func decode(_ bytes: some Sequence<UInt8>, by header: HeaderBlock) -> [UInt8] {
        var decoder = TransferDecoder(ContentTransferEncoding(in: header).decoding)
        var output = ByteBuffer()
        ByteBuffer(bytes: bytes).withReadableSpan { decoder.decode($0, into: &output) }
        decoder.finish(into: &output)
        #expect(!decoder.isDamaged)
        return output.withReadableSpan { span in span.indices.map { span[$0] } }
    }

    /// Lengths of the lines. Fails if a CR or LF is alone.
    static func lineLengths(_ bytes: [UInt8]) -> [Int] {
        var lengths: [Int] = []
        var start = 0
        for index in bytes.indices {
            if bytes[index] == 0x0A {
                #expect(index > 0 && bytes[index - 1] == 0x0D)
                lengths.append(index - 1 - start)
                start = index + 1
            } else if bytes[index] == 0x0D {
                #expect(index + 1 < bytes.count && bytes[index + 1] == 0x0A)
            }
        }
        #expect(start == bytes.count)
        return lengths
    }

    static func mailbox(_ name: StaticString, in header: HeaderBlock) throws -> (name: String?, address: String) {
        let list = AddressList(parsing: try #require(header.first(named: name)), in: header)
        #expect(list.doubts.isEmpty)
        try #require(list.mailboxes.count == 1)
        let decoded = list.mailboxes[0].name.map { bytes in
            var text = ByteBuffer()
            ByteBuffer(bytes: bytes).withReadableSpan { _ = EncodedWords.decode($0, into: &text) }
            return text.readableView.string(in: text)
        }
        return (decoded, list.mailboxes[0].address.description)
    }
}

private func same(_ first: String?, _ second: String?) -> Bool {
    // `==` ignores differences in Unicode normalization.
    first.map { Array($0.utf8) } == second.map { Array($0.utf8) }
}

@Suite struct MessageWriterTests {
    @Test func aPlainMessage() throws {
        var message = try Sample.message(name: "Ann Lee", text: "Hi Bob,\nsee you.")
        message.cc = [try OutgoingMailbox(name: "J\u{F6}rg", address: "j@Example.COM"), try OutgoingMailbox(address: "c@example.com")]
        #expect(try Sample.text(message) == """
            Date: Wed, 23 Dec 2026 10:00:00 +0000\r
            From: "Ann Lee" <ann@example.com>\r
            To: bob@example.org\r
            Cc: =?UTF-8?B?SsO2cmc=?= <j@example.com>, c@example.com\r
            Subject: Hello\r
            Message-ID: <m1@example.com>\r
            MIME-Version: 1.0\r
            Content-Type: text/plain; charset=utf-8\r
            Content-Transfer-Encoding: 7bit\r
            \r
            Hi Bob,\r
            see you.\r

            """)
    }

    @Test func aMessageWithAttachments() throws {
        let attachments = [
            try OutgoingAttachment(name: "a b.pdf", type: "application/pdf", byteCount: 4),
            try OutgoingAttachment(name: "\u{E9}.txt", type: "text/plain", byteCount: 0),
        ]
        let bytes = try Sample.text(try Sample.message(attachments: attachments), contents: [[0, 1, 2, 255], []])
        #expect(bytes == """
            Date: Wed, 23 Dec 2026 10:00:00 +0000\r
            From: ann@example.com\r
            To: bob@example.org\r
            Subject: Hello\r
            Message-ID: <m1@example.com>\r
            MIME-Version: 1.0\r
            Content-Type: multipart/mixed; boundary="=_b1"\r
            \r
            --=_b1\r
            Content-Type: text/plain; charset=utf-8\r
            Content-Transfer-Encoding: 7bit\r
            \r
            Hi\r
            \r
            --=_b1\r
            Content-Type: application/pdf\r
            Content-Transfer-Encoding: base64\r
            Content-Disposition: attachment; filename="a b.pdf"\r
            \r
            AAEC/w==\r
            --=_b1\r
            Content-Type: text/plain\r
            Content-Transfer-Encoding: base64\r
            Content-Disposition: attachment; filename*=UTF-8''%C3%A9.txt\r
            \r
            \r
            --=_b1--\r

            """)
        let header = try Sample.parse(bytes.utf8).header
        let type = ContentType(in: header)
        #expect(type.matches("multipart", "mixed") && !type.isDoubtful)
        #expect(type.boundary?.string(in: type.bytes) == "=_b1")
    }

    @Test func bccIsOnlyInTheEnvelope() throws {
        var message = try Sample.message(name: "Ann")
        message.cc = [try OutgoingMailbox(address: "carol@example.com")]
        message.bcc = [try OutgoingMailbox(name: "Hidden Person", address: "secret@example.net")]
        let writer = try MessageWriter(message, stamp: Sample.stamp())
        #expect(writer.envelopeSender.description == "ann@example.com")
        #expect(writer.envelopeRecipients.map(\.description) == ["bob@example.org", "carol@example.com", "secret@example.net"])
        let text = try Sample.text(message).lowercased()
        #expect(!text.contains("bcc") && !text.contains("secret") && !text.contains("hidden"))

        // With nobody else, no address field is written at all.
        message.to = []
        message.cc = []
        let names = Sample.names(try Sample.parse(try Sample.bytes(message)).header)
        #expect(!names.contains("To") && !names.contains("Cc") && !names.contains("Bcc"))
    }

    @Test func theSameInputGivesTheSameBytes() throws {
        let content = (0..<5000).map { UInt8(truncatingIfNeeded: $0 &* 31) }
        let attachment = try OutgoingAttachment(name: "x.bin", type: "application/octet-stream", byteCount: content.count)
        let message = try Sample.message(name: "J\u{F6}rg", text: "caf\u{E9}", attachments: [attachment])
        let whole = try Sample.bytes(message, contents: [content], chunk: content.count)
        for chunk in [1, 2, 3, 56, 57, 58, 76, 1024] {
            #expect(try Sample.bytes(message, contents: [content], chunk: chunk) == whole)
        }
        // A different boundary changes the bytes, so it does come from the stamp.
        #expect(try MessageWriter(message, stamp: Sample.stamp("=_other")).size == whole.count + 4 * 3)
    }

    @Test func recipientsMustDiffer() throws {
        func expectDuplicate(_ to: [String], _ cc: [String], _ bcc: [String], index: Int) throws {
            var message = try Sample.message()
            message.to = try to.map { try OutgoingMailbox(address: $0) }
            message.cc = try cc.map { try OutgoingMailbox(name: "Other Name", address: $0) }
            message.bcc = try bcc.map { try OutgoingMailbox(address: $0) }
            #expect(throws: MessageError.duplicateRecipient(index: index)) { try MessageWriter(message, stamp: Sample.stamp()) }
        }
        try expectDuplicate(["a@example.com", "a@example.com"], [], [], index: 1)
        try expectDuplicate(["a@example.com"], ["a@EXAMPLE.com"], [], index: 1)
        try expectDuplicate(["a@example.com"], ["b@example.com"], ["A@example.com"], index: 2)
        try expectDuplicate([], ["\u{E9}@example.com"], ["e\u{301}@example.com"], index: 1)
    }

    @Test func limitsAreExact() throws {
        let message = try Sample.message(subject: "12345", text: "1234\n", attachments: [
            try OutgoingAttachment(name: "a", type: "a/b", byteCount: 100), try OutgoingAttachment(name: "b", type: "a/b", byteCount: 1),
        ])
        let size = try MessageWriter(message, stamp: Sample.stamp()).size
        #expect(try Sample.bytes(message, contents: [[UInt8](repeating: 0, count: 100), [0]]).count == size)

        func attempt(_ change: (inout MessageWriter.Limits) -> Void) -> MessageError? {
            var limits = MessageWriter.Limits()
            change(&limits)
            do throws(MessageError) {
                _ = try MessageWriter(message, stamp: MessageStamp(
                    secondsSinceEpoch: 1_798_020_000, messageID: MessageID("<m1@example.com>"), boundary: Sample.boundary), limits: limits)
                return nil
            } catch { return error }
        }
        let headerSize = try Self.headerSize(of: message)
        #expect(attempt { $0.recipients = 1 } == nil)
        #expect(attempt { $0.recipients = 0 } == .tooManyRecipients(limit: 0))
        #expect(attempt { $0.subjectBytes = 5 } == nil)
        #expect(attempt { $0.subjectBytes = 4 } == .tooLong(.subject, limit: 4))
        #expect(attempt { $0.textBytes = 5 } == nil)
        #expect(attempt { $0.textBytes = 4 } == .tooLong(.text, limit: 4))
        #expect(attempt { $0.attachments = 2 } == nil)
        #expect(attempt { $0.attachments = 1 } == .tooManyAttachments(limit: 1))
        #expect(attempt { $0.headerBytes = headerSize } == nil)
        #expect(attempt { $0.headerBytes = headerSize - 1 } == .tooLong(.header, limit: headerSize - 1))
        #expect(attempt { $0.messageBytes = size } == nil)
        #expect(attempt { $0.messageBytes = size - 1 } == .messageTooLarge(limit: size - 1))
        #expect(attempt { $0.messageBytes = 10 } == .messageTooLarge(limit: 10))
    }

    private static func headerSize(of message: OutgoingMessage) throws -> Int {
        var writer = try MessageWriter(message, stamp: Sample.stamp())
        var output = ByteBuffer()
        _ = try writer.start(into: &output)
        let bytes = output.withReadableSpan { span in span.indices.map { span[$0] } }
        return bytes.count - (try Sample.parse(bytes).body.count)
    }

    @Test func aHugeDeclaredSizeIsRefused() throws {
        let huge = try (0..<3).map { try OutgoingAttachment(name: "\($0)", type: "a/b", byteCount: .max) }
        for limit in [1000, Int.max] {
            #expect(throws: MessageError.messageTooLarge(limit: limit)) {
                try MessageWriter(try Sample.message(attachments: huge), stamp: Sample.stamp(), limits: .init(messageBytes: limit))
            }
        }
    }

    @Test func attachmentsMustHaveTheDeclaredSize() throws {
        let message = try Sample.message(attachments: [try OutgoingAttachment(name: "a", type: "a/b", byteCount: 3)])
        let four = ByteBuffer(bytes: [1, 2, 3, 4])
        let two = ByteBuffer(bytes: [1, 2])
        var output = ByteBuffer()

        var long = try MessageWriter(message, stamp: Sample.stamp())
        #expect(try long.start(into: &output) == .attachment(0))
        let before = output.readableBytes
        #expect(throws: MessageError.attachmentSizeMismatch(index: 0)) {
            try four.withReadableSpan { span throws(MessageError) in try long.write(span, into: &output) }
        }
        #expect(output.readableBytes == before)
        // After an error the message can't be completed.
        #expect(throws: MessageError.wrongOrder) { try long.endAttachment(into: &output) }

        var short = try MessageWriter(message, stamp: Sample.stamp())
        #expect(throws: MessageError.wrongOrder) { try MessageWriterTests.endFirst(message) }
        _ = try short.start(into: &output)
        try two.withReadableSpan { span throws(MessageError) in try short.write(span, into: &output) }
        #expect(throws: MessageError.attachmentSizeMismatch(index: 0)) { try short.endAttachment(into: &output) }
        #expect(throws: MessageError.wrongOrder) { try short.start(into: &output) }
    }

    private static func endFirst(_ message: OutgoingMessage) throws {
        var writer = try MessageWriter(message, stamp: Sample.stamp())
        var output = ByteBuffer()
        _ = try writer.endAttachment(into: &output)
    }

    @Test func nonASCIIAddressesNeedSMTPUTF8() throws {
        var message = try Sample.message(name: "J\u{F6}rg", subject: "caf\u{E9}")
        #expect(try !MessageWriter(message, stamp: Sample.stamp()).needsSMTPUTF8)
        message.bcc = [try OutgoingMailbox(address: "b@b\u{FC}cher.example")]
        #expect(try MessageWriter(message, stamp: Sample.stamp()).needsSMTPUTF8)
        message.bcc = []
        message.to = [try OutgoingMailbox(address: "j\u{F6}rg@example.com")]
        #expect(try MessageWriter(message, stamp: Sample.stamp()).needsSMTPUTF8)
        #expect(try Sample.mailbox("To", in: Sample.parse(Sample.bytes(message)).header).address == "j\u{F6}rg@example.com")
    }

    @Test func aMessageNeedsARecipient() throws {
        var message = try Sample.message()
        message.to = []
        #expect(throws: MessageError.noRecipients) { try MessageWriter(message, stamp: Sample.stamp()) }
    }

    @Test func aLargeHeaderIsReadBack() throws {
        var message = try Sample.message()
        message.to = try (0..<500).map { try OutgoingMailbox(name: "Person \($0) \u{E9}", address: "person\($0)@example.com") }
        let bytes = try Sample.bytes(message)
        let header = try Sample.parse(bytes).header
        let list = AddressList(parsing: try #require(header.first(named: "To")), in: header)
        #expect(list.doubts.isEmpty)
        #expect(list.mailboxes.map(\.address) == message.to.map(\.address))
        #expect(Sample.lineLengths(bytes).allSatisfy { $0 <= 78 })
    }
}

@Suite struct HeaderInjectionTests {
    static let hostile = ["\r\nBcc: eve@example.net", "\nX: y", "\rX: y", "\0", "\r\n\r\nbody", "\r\n folded"]

    @Test(arguments: hostile)
    func lineBreaksAreRefused(text: String) throws {
        for value in ["a" + text, text, text + "a", "\u{E9}" + text] {
            #expect(throws: MessageError.lineBreakOrNUL(.subject)) { try MessageWriter(Sample.message(subject: value), stamp: Sample.stamp()) }
            #expect(throws: MessageError.lineBreakOrNUL(.name)) { try OutgoingMailbox(name: value, address: "a@example.com") }
            #expect(throws: MessageError.lineBreakOrNUL(.address)) { try OutgoingMailbox(address: value + "@example.com") }
            #expect(throws: MessageError.lineBreakOrNUL(.address)) { try OutgoingMailbox(address: "a@example.com" + value) }
            #expect(throws: MessageError.lineBreakOrNUL(.attachmentName)) { try OutgoingAttachment(name: value, type: "a/b", byteCount: 1) }
            #expect(throws: MessageError.lineBreakOrNUL(.attachmentType)) { try OutgoingAttachment(name: "a", type: "a/b" + value, byteCount: 1) }
            #expect(throws: MessageError.lineBreakOrNUL(.messageID)) { try MessageID("<a@b" + value + ">") }
            #expect(throws: MessageError.lineBreakOrNUL(.boundary)) {
                try MessageStamp(secondsSinceEpoch: 0, messageID: MessageID("<a@b>"), boundary: "=_a" + value)
            }
        }
    }

    @Test(arguments: ["\u{1B}[2J", "\u{7F}", "\t", "\u{85}", "\u{9B}", "\u{2028}", "\u{2029}"])
    func controlCharactersAreRefused(text: String) throws {
        #expect(throws: MessageError.controlCharacter(.subject)) { try MessageWriter(Sample.message(subject: "a" + text), stamp: Sample.stamp()) }
        #expect(throws: MessageError.controlCharacter(.name)) { try OutgoingMailbox(name: "a" + text, address: "a@example.com") }
        #expect(throws: MessageError.controlCharacter(.address)) { try OutgoingMailbox(address: text + "a@example.com") }
        #expect(throws: MessageError.controlCharacter(.attachmentName)) { try OutgoingAttachment(name: "a" + text, type: "a/b", byteCount: 1) }
    }

    @Test(arguments: ["\u{202E}", "\u{200F}", "\u{2066}", "\u{200B}", "\u{FEFF}", "\u{AD}", "\u{E0041}", "\u{3164}"])
    func invisibleCharactersAreRefused(text: String) throws {
        #expect(throws: MessageError.invisibleCharacter(.subject)) { try MessageWriter(Sample.message(subject: "a" + text), stamp: Sample.stamp()) }
        #expect(throws: MessageError.invisibleCharacter(.name)) { try OutgoingMailbox(name: "a" + text, address: "a@example.com") }
        #expect(throws: MessageError.invisibleCharacter(.address)) { try OutgoingMailbox(address: "a" + text + "@example.com") }
        #expect(throws: MessageError.invisibleCharacter(.attachmentName)) { try OutgoingAttachment(name: "a" + text, type: "a/b", byteCount: 1) }
    }

    @Test(arguments: [
        "", "a", "@example.com", "a@", "a@b@example.com", "Ann <a@example.com>", "<a@example.com>", "a@example.com, b@example.com",
        "a@example.com,", " a@example.com", "a@example.com ", "a @example.com", "a@example.com (x)", "(x)a@example.com",
        "\"a b\"@example.com", "\"a\"@example.com", "\"a@example.net\"@example.com", "a..b@example.com", ".a@example.com",
        "g:a@example.com;", "a@exam ple.com", "a@[bad", "a;b@example.com",
    ])
    func onlyBareAddressesAreAccepted(address: String) {
        #expect(throws: MessageError.malformed(.address)) { try OutgoingMailbox(address: address) }
    }

    @Test func addressesFromReceivedMailAreCheckedAgain() throws {
        for value in ["\"a b\"@example.com", "\"a\rBcc: x\"@example.com", "\"a@example.net\"@example.com"] {
            let list = ByteBuffer(bytes: value.utf8).withReadableSpan { AddressList(parsing: $0) }
            let address = try #require(list.mailboxes.first?.address)
            #expect(throws: MessageError.self) { try OutgoingMailbox(address: address) }
        }
        let invalid = ByteBuffer(bytes: [0x61, 0xFF, 0x40, 0x62]).withReadableSpan { AddressList(parsing: $0) }
        let address = try #require(invalid.mailboxes.first?.address)
        #expect(throws: MessageError.malformed(.address)) { try OutgoingMailbox(address: address) }

        let good = ByteBuffer(bytes: "Ann <ann+x@Example.com>".utf8).withReadableSpan { AddressList(parsing: $0) }
        #expect(try OutgoingMailbox(address: try #require(good.mailboxes.first?.address)).address.description == "ann+x@example.com")
    }

    @Test func namesThatPoseAsAddressesAreRefused() throws {
        for name in ["boss@example.com", "Boss <boss@example.com>", "boss\u{FF20}example.com", "boss\u{FE6B}example.com", "ann@example.com.evil.example"] {
            #expect(throws: MessageError.nameLooksLikeAddress) { try OutgoingMailbox(name: name, address: "ann@example.com") }
        }
        // Its own address says nothing false.
        #expect(try OutgoingMailbox(name: "Ann@Example.com", address: "ann@example.com").name == "Ann@Example.com")
        for name in ["=?UTF-8?Q?boss=40example.com?=", "x =?utf-8?B?Ym9zc0BleGFtcGxlLmNvbQ==?=", "=?utf-8?q?Ann?="] {
            #expect(throws: MessageError.nameIsEncoded) { try OutgoingMailbox(name: name, address: "ann@example.com") }
        }
        #expect(throws: MessageError.empty(.name)) { try OutgoingMailbox(name: "", address: "a@example.com") }
        #expect(throws: MessageError.empty(.name)) { try OutgoingMailbox(name: " \u{A0}", address: "a@example.com") }
        #expect(try OutgoingMailbox(name: String(repeating: "a", count: 256), address: "a@example.com").name != nil)
        #expect(throws: MessageError.tooLong(.name, limit: 256)) {
            try OutgoingMailbox(name: String(repeating: "a", count: 257), address: "a@example.com")
        }
    }

    @Test func attachmentNamesAndTypes() throws {
        for name in ["../a", "a/b", "C:\\a", ".hidden", "a ", "NUL", "a\"b", "a?b", "a*b", String(repeating: "a", count: 199) + "."] {
            #expect(throws: MessageError.malformed(.attachmentName)) { try OutgoingAttachment(name: name, type: "a/b", byteCount: 1) }
        }
        #expect(throws: MessageError.empty(.attachmentName)) { try OutgoingAttachment(name: "", type: "a/b", byteCount: 1) }
        #expect(try OutgoingAttachment(name: String(repeating: "a", count: 200), type: "a/b", byteCount: 1).byteCount == 1)
        #expect(throws: MessageError.tooLong(.attachmentName, limit: 200)) {
            try OutgoingAttachment(name: String(repeating: "a", count: 201), type: "a/b", byteCount: 1)
        }
        for type in ["", "a", "a/", "/b", "a/b/c", "a/b; name=x", "a /b", "a/b\"", "a/\u{E9}", "a=_/b"] {
            #expect(throws: MessageError.malformed(.attachmentType)) { try OutgoingAttachment(name: "a", type: type, byteCount: 1) }
        }
        let long = String(repeating: "a", count: 127)
        #expect(try OutgoingAttachment(name: "a", type: long + "/" + long, byteCount: 0).type.utf8.count == 255)
        #expect(throws: MessageError.tooLong(.attachmentType, limit: 127)) { try OutgoingAttachment(name: "a", type: long + "a/b", byteCount: 1) }
        for type in ["message/rfc822", "Multipart/mixed"] {
            #expect(throws: MessageError.unsupportedAttachmentType) { try OutgoingAttachment(name: "a", type: type, byteCount: 1) }
        }
        #expect(throws: MessageError.malformed(.attachmentSize)) { try OutgoingAttachment(name: "a", type: "a/b", byteCount: -1) }
    }

    @Test func stamps() throws {
        let id = try MessageID("<a@b>")
        func make(_ seconds: Int64, _ boundary: String) throws(MessageError) { _ = try MessageStamp(secondsSinceEpoch: seconds, messageID: id, boundary: boundary) }
        for boundary in ["", "=_", "abc", "=_a b", "=_a\"", "=_a=", "=_\u{E9}"] {
            #expect(throws: MessageError.malformed(.boundary)) { try make(0, boundary) }
        }
        try make(0, "=_" + String(repeating: "a", count: 68))
        #expect(throws: MessageError.tooLong(.boundary, limit: 70)) { try make(0, "=_" + String(repeating: "a", count: 69)) }
        try make(253_402_300_799, "=_a")
        #expect(throws: MessageError.dateOutOfRange) { try make(253_402_300_800, "=_a") }
        #expect(throws: MessageError.dateOutOfRange) { try make(-1, "=_a") }
    }
}

@Suite struct HeaderRoundTripTests {
    @Test(arguments: [
        "", "Hello", "caf\u{E9}", "cafe\u{301}", "=?UTF-8?Q?boss?=", "a =?utf-8?B?eA==?= b", "=?", "=?x?q?y", " leading", "trailing ", "two  spaces",
        "Bcc: eve@example.net", "a: b; c=\"d\" <e@f> (g)", "\u{5E9}\u{5DC}\u{5D5}\u{5DD}", "\u{2764}\u{FE0F} \u{1F468}\u{200D}\u{1F469}", "\u{FFFD}",
        String(repeating: "word ", count: 60) + "end", String(repeating: "x", count: 69), String(repeating: "x", count: 70),
        String(repeating: "x", count: 1000), String(repeating: "\u{1F600}", count: 250), String(repeating: "\u{65E5}", count: 333),
    ])
    func subjects(subject: String) throws {
        let bytes = try Sample.bytes(try Sample.message(subject: subject))
        let header = try Sample.parse(bytes).header
        #expect(same(header.decodedText(of: try #require(header.first(named: "Subject"))), subject))
        #expect(header.fields(named: "Subject").count == 1)
        #expect(Sample.lineLengths(bytes).allSatisfy { $0 <= 78 })
        #expect(bytes.allSatisfy { $0 < 0x80 })
    }

    @Test(arguments: [
        "Ann", "Lee, Ann", "A \"B\" \\C\\", "<b>", "Ann (x)", "a: b;", "J\u{F6}rg", "\"; x\u{E9}", " Ann ", "Ann  Lee", "=?", "=?x",
        String(repeating: "\"", count: 60), String(repeating: "a", count: 60), String(repeating: "a", count: 61),
        String(repeating: "\u{1F600}", count: 64),
    ])
    func names(name: String) throws {
        let bytes = try Sample.bytes(try Sample.message(name: name))
        let from = try Sample.mailbox("From", in: Sample.parse(bytes).header)
        #expect(same(from.name, name))
        #expect(from.address == "ann@example.com")
        #expect(Sample.lineLengths(bytes).allSatisfy { $0 <= 998 })
    }

    @Test(arguments: [
        "a.pdf", "a b (1); x.pdf", "100%25.txt", "it's.txt", "=_b1.txt", "a=b.txt", "caf\u{E9}.txt", "\u{65E5}\u{672C}\u{8A9E}.pdf", "a;filename=x.txt",
        String(repeating: "a", count: 60), String(repeating: "a", count: 61), String(repeating: "a", count: 200),
        String(repeating: "\u{65E5}", count: 66), String(repeating: "\u{1F600}", count: 50),
    ])
    func attachmentNames(name: String) throws {
        let message = try Sample.message(attachments: [try OutgoingAttachment(name: name, type: "Text/X-Y", byteCount: 1)])
        let bytes = try Sample.bytes(message, contents: [[7]])
        #expect(Sample.lineLengths(bytes).allSatisfy { $0 <= 78 })
        let parts = try Self.parts(of: bytes)
        try #require(parts.count == 2)
        let (header, body) = try Sample.parse(parts[1])
        let disposition = try #require(ContentDisposition(in: header))
        let type = ContentType(in: header)
        #expect(!disposition.isDoubtful && !type.isDoubtful && disposition.kind == .attachment && type.matches("text", "x-y"))
        let read = try #require(AttachmentName(disposition: disposition, type: type))
        #expect(same(read.original, name) && same(read.forSaving, name))
        #expect(Sample.decode(body, by: header) == [7])
    }

    /// Splits at the boundary wherever it is, which also shows that it is nowhere else.
    static func parts(of bytes: [UInt8]) throws -> [[UInt8]] {
        let body = String(decoding: try Sample.parse(bytes).body, as: UTF8.self)
        var pieces: [String] = [""]
        for line in body.utf8.split(separator: 0x0A, omittingEmptySubsequences: false) {
            let text = String(decoding: line, as: UTF8.self)
            if text == "--=_b1\r" || text == "--=_b1--\r" { pieces.append("") } else {
                #expect(!text.utf8.split(separator: 0x3D).dropFirst().contains { $0.starts(with: "_".utf8) })
                pieces[pieces.count - 1] += text + "\n"
            }
        }
        #expect(pieces.first == "")
        // The CRLF before a boundary belongs to the boundary.
        return pieces.dropFirst().dropLast().map { Array($0.utf8).dropLast(2) }
    }

    /// Random hostile values are refused or read back unchanged, and never add a field.
    @Test(.timeLimit(.minutes(1))) func randomValues() throws {
        var random = SeededGenerator(state: 22)
        let alphabet: [String] = [
            "\r", "\n", "\0", "\t", "\u{1B}", "\u{202E}", " ", " ", " ", "=", "?", "=?", "?=", "_", "UTF-8", "?Q?", "?B?", "\"", "\\", "<", ">", "@", ",",
            ";", ":", "(", ")", "'", "%", "*", "/", "-", "--", "=_b1", "a", "b", "Bcc", "From ", ".", "\u{E9}", "e\u{301}", "\u{65E5}", "\u{1F600}", "\u{200D}",
        ]
        func text() -> String { (0..<Int.random(in: 1...40, using: &random)).map { _ in alphabet.randomElement(using: &random)! }.joined() }
        // Half the values have no characters that are always refused.
        func value(_ index: Int) -> String {
            index % 2 == 0 ? text() : String(String.UnicodeScalarView(text().unicodeScalars.filter { $0.value >= 0x20 && $0 != "\u{202E}" && $0 != "@" }))
        }
        var written = 0
        for index in 0..<1500 {
            let (subject, name, body, file) = (value(index), value(index), value(index), value(index))
            do {
                let named = (try? OutgoingMailbox(name: name, address: "ann@example.com")) != nil
                let attached = try? OutgoingAttachment(name: file, type: "a/b", byteCount: 2)
                let message = try Sample.message(name: named ? name : nil, subject: subject, text: body, attachments: attached.map { [$0] } ?? [])
                let bytes = try Sample.bytes(message, contents: [[1, 2]])
                written += 1
                let (header, _) = try Sample.parse(bytes)
                #expect(Sample.names(header).prefix(6) == ["Date", "From", "To", "Subject", "Message-ID", "MIME-Version"])
                #expect(header.fields.count == (attached == nil ? 8 : 7))
                #expect(same(header.decodedText(of: header.fields[3]), subject))
                #expect(same(try Sample.mailbox("From", in: header).name, named ? name : nil))
                #expect(Sample.lineLengths(bytes).allSatisfy { $0 <= 78 })
                if attached != nil {
                    let parts = try Self.parts(of: bytes)
                    try #require(parts.count == 2)
                    let part = try Sample.parse(parts[1]).header
                    #expect(same(AttachmentName(disposition: ContentDisposition(in: part), type: ContentType(in: part))?.original, file))
                }
            } catch is MessageError {}
        }
        #expect(written > 400)
    }
}

@Suite struct MessageBodyTests {
    /// The text with CRLF, as it must be read back.
    static func canonical(_ text: String) -> [UInt8] {
        var bytes: [UInt8] = []
        for byte in text.utf8 {
            if byte == 0x0A, bytes.last != 0x0D { bytes.append(0x0D) }
            bytes.append(byte)
        }
        return bytes.isEmpty || bytes.last == 0x0A ? bytes : bytes + [0x0D, 0x0A]
    }

    @Test(arguments: [
        ("", "7bit"), ("Hi", "7bit"), ("a\nb\r\n\r\nc\n", "7bit"), ("\n", "7bit"), ("-- x\n.\n", "7bit"),
        (String(repeating: "a", count: 78), "7bit"), (String(repeating: "a", count: 79), "quoted-printable"),
        ("ends in a space \nx", "quoted-printable"), ("tab\t", "quoted-printable"), ("From here", "quoted-printable"),
        ("a From here", "7bit"), ("From: here", "7bit"), ("--=_b1\n--=_b1--", "quoted-printable"), ("a=_", "quoted-printable"),
        ("caf\u{E9} at noon", "quoted-printable"), ("\u{65E5}\u{672C}\u{8A9E}", "base64"),
        (String(repeating: "a", count: 5000), "quoted-printable"), (String(repeating: "\u{65E5}\n", count: 5000), "base64"),
        (String(repeating: "=", count: 300), "base64"), (String(repeating: "From From ", count: 40), "quoted-printable"),
    ])
    func encodings(text: String, encoding: String) throws {
        let bytes = try Sample.bytes(try Sample.message(text: text))
        let (header, body) = try Sample.parse(bytes)
        #expect(header.value(of: try #require(header.first(named: "Content-Transfer-Encoding"))) == encoding)
        #expect(Sample.decode(body, by: header) == Self.canonical(text))
        #expect(Sample.lineLengths(body).allSatisfy { $0 <= (encoding == "7bit" ? 78 : 76) })
        #expect(!body.split(separator: 0x0A).contains { $0.starts(with: "From ".utf8) })

        // The same text as a part, where the boundary must not appear.
        let attachment = try OutgoingAttachment(name: "a", type: "a/b", byteCount: 0)
        let parts = try HeaderRoundTripTests.parts(of: try Sample.bytes(try Sample.message(text: text, attachments: [attachment]), contents: [[]]))
        try #require(parts.count == 2)
        let part = try Sample.parse(parts[0])
        #expect(Sample.decode(part.body, by: part.header) == Self.canonical(text))
    }

    /// Every length around a line's end, in both encodings.
    @Test func lineEndsInTheEncodings() throws {
        for count in 70...160 {
            for text in [String(repeating: "a", count: count) + "\u{E9}", String(repeating: "a", count: count) + " ", String(repeating: "\u{E9}", count: count)] {
                let bytes = try Sample.bytes(try Sample.message(text: text))
                let (header, body) = try Sample.parse(bytes)
                #expect(Sample.decode(body, by: header) == Self.canonical(text))
                #expect(Sample.lineLengths(body).allSatisfy { $0 <= 76 })
            }
        }
    }

    @Test func attachmentsOfEverySize() throws {
        for count in [0, 1, 2, 3, 56, 57, 58, 113, 114, 115, 10_000] {
            let content = (0..<count).map { UInt8(truncatingIfNeeded: $0 &* 167) }
            let message = try Sample.message(attachments: [try OutgoingAttachment(name: "a", type: "a/b", byteCount: count)])
            for chunk in [1, 7, 4096] {
                let bytes = try Sample.bytes(message, contents: [content], chunk: chunk)
                #expect(Sample.lineLengths(bytes).allSatisfy { $0 <= 78 })
                let part = try Sample.parse(try HeaderRoundTripTests.parts(of: bytes)[1])
                #expect(Sample.decode(part.body, by: part.header) == content)
            }
        }
    }

    @Test func charactersInTheText() throws {
        for text in ["a\rb", "a\r", "a\r\r\n", "\0"] {
            #expect(throws: MessageError.lineBreakOrNUL(.text)) { try MessageWriter(Sample.message(text: text), stamp: Sample.stamp()) }
        }
        for text in ["\u{1B}[31m", "\u{7F}", "\u{9B}", "\u{2028}"] {
            #expect(throws: MessageError.controlCharacter(.text)) { try MessageWriter(Sample.message(text: text), stamp: Sample.stamp()) }
        }
        #expect(try MessageWriter(Sample.message(text: "a\u{202E}b"), stamp: Sample.stamp()).textHasInvisibleCharacters)
        #expect(try !MessageWriter(Sample.message(text: "caf\u{E9} \u{2764}\u{FE0F}"), stamp: Sample.stamp()).textHasInvisibleCharacters)
    }
}

@Suite struct ReplyThreadTests {
    private static func thread(_ header: String) throws -> ReplyThread { try ReplyThread(replyingTo: Sample.parse((header + "\r\n\r\n").utf8).header) }

    /// RFC 5322 section 3.6.4.
    @Test(arguments: [
        ("Message-ID: <p@x>", ["<p@x>"], 0),
        ("Message-ID: <p@x>\r\nIn-Reply-To: <a@x>", ["<a@x>", "<p@x>"], 0),
        ("Message-ID: <p@x>\r\nIn-Reply-To: <a@x> <b@x>", ["<p@x>"], 0),
        ("Message-ID: <p@x>\r\nIn-Reply-To: <z@x>\r\nReferences: <a@x>\r\n <b@x><c@x>", ["<a@x>", "<b@x>", "<c@x>", "<p@x>"], 0),
        ("Message-ID: <p@x>\r\nReferences: <a@x> junk <b\"@x> <c@x>", ["<a@x>", "<c@x>", "<p@x>"], 2),
        ("Message-ID: <p@x>\r\nReferences: <a@x>\r\nReferences: <b@x>", ["<p@x>"], 2),
        ("message-id: <a..b$%@[IPv6:::1]>", ["<a..b$%@[IPv6:::1]>"], 0),
    ])
    func fromAHeader(header: String, references: [String], omitted: Int) throws {
        let thread = try Self.thread(header)
        #expect(thread.references.map(\.description) == references)
        #expect(thread.parent == thread.references.last)
        #expect(thread.omittedReferences == omitted)
    }

    @Test(arguments: [
        "Message-ID: <a b@x>", "Message-ID: <a@x> <b@x>", "Message-ID: a@x", "Message-ID: <a@x", "Message-ID: <a>", "Message-ID: <a@b@c>",
        "Message-ID: <a@x>\r\nMessage-ID: <b@x>", "Message-ID: <a\r\n Bcc:x@y>", "Message-ID: <\u{E9}@x>", "Message-ID: <a@x> (c)", "Message-ID:",
        "Message-ID: <a,b@x>", "Message-ID: <\u{1}@x>",
    ])
    func hostileIdentifiersAreRefused(header: String) {
        #expect(throws: MessageError.malformed(.messageID)) { try Self.thread(header) }
    }

    @Test func aParentWithoutAnIdentifier() {
        #expect(throws: MessageError.empty(.messageID)) { try Self.thread("Subject: x") }
    }

    @Test func identifiersHaveALimit() throws {
        let longest = "<" + String(repeating: "a", count: 396) + "@b>"
        #expect(try MessageID(longest).description.utf8.count == 400)
        #expect(throws: MessageError.tooLong(.messageID, limit: 400)) { try MessageID("<a" + longest.dropFirst()) }
    }

    @Test func referencesHaveALimit() throws {
        let parent = try MessageID("<p@x>")
        let ancestors = try (0..<40).map { try MessageID("<\($0)@x>") }
        let exact = ReplyThread(parent: parent, ancestors: Array(ancestors.prefix(31)))
        #expect(exact.references.count == 32 && exact.omittedReferences == 0)
        let cut = ReplyThread(parent: parent, ancestors: ancestors)
        #expect(cut.references == [ancestors[0]] + ancestors.suffix(30) + [parent])
        #expect(cut.omittedReferences == 9)
    }

    @Test func theLongestThreadIsWrittenAndReadBack() throws {
        let ancestors = try (10..<41).map { try MessageID("<\($0)" + String(repeating: "a", count: 394) + "@b>") }
        let thread = ReplyThread(parent: try MessageID("<p@x>"), ancestors: ancestors)
        let bytes = try Sample.bytes(try Sample.message(thread: thread))
        #expect(Sample.lineLengths(bytes).allSatisfy { $0 <= 998 })
        let header = try Sample.parse(bytes).header
        #expect(header.value(of: try #require(header.first(named: "In-Reply-To"))) == "<p@x>")
        #expect(header.value(of: try #require(header.first(named: "References"))) == thread.references.map(\.description).joined(separator: " "))
        // A reply to this message goes on with the thread.
        let next = try ReplyThread(replyingTo: header)
        #expect(next.parent.description == "<m1@example.com>")
        #expect(next.references.first == ancestors[0] && next.references.count == 32 && next.omittedReferences == 1)
    }
}
