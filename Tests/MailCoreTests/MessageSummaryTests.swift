import HTTPCore
import MailCore
import MailTestSupport
import Testing

/// What a summary says, in a form that can be compared.
private struct Summary: Equatable, Sendable {
    /// `plain:text` or `html:text`, with `…` when cut and `?` when the character set was guessed.
    var texts: [String] = []
    /// `name|type|size`.
    var attachments: [String] = []
    var others: [String] = []
    var items: [MessageSummary.Item] = []
}

private func describe(_ item: MessageSummary.Item) -> String { "\(item.name ?? "-")|\(item.type)|\(item.size)" }

private func summarize(
    _ pieces: [ArraySlice<UInt8>], preferring preference: MessageSummary.Preference = .plain, textLimit: Int = 1000
) throws(MIMEParserError) -> Summary {
    var parser = MIMEParser(limits: MIMELimits(headerLineLength: 1000))
    var summary = MessageSummary(preferring: preference, textLimit: textLimit)
    for piece in pieces {
        var rest = piece
        while !rest.isEmpty {
            rest = rest.dropFirst(ByteBuffer(bytes: rest).withReadableSpan { parser.append($0) })
            while let event = try parser.next() { summary.add(event, from: parser.buffer) }
        }
    }
    parser.finish()
    while let event = try parser.next() { summary.add(event, from: parser.buffer) }
    var result = Summary()
    for text in summary.texts {
        result.texts.append((text.isHTML ? "html:" : "plain:") + text.utf8.readableView.string(in: text.utf8)
            + (text.isTruncated ? "…" : "") + (text.isGuessed ? "?" : ""))
        result.items.append(text.item)
    }
    for item in summary.attachments {
        result.attachments.append(describe(item))
        result.items.append(item)
    }
    for item in summary.otherVersions { result.others.append(describe(item)) }
    return result
}

/// Summarizes with every cut, which must all agree.
private func summarize(
    _ input: [UInt8], preferring preference: MessageSummary.Preference = .plain, textLimit: Int = 1000
) throws -> Summary {
    let mismatch = SplitCheck.mismatch(in: input) { (pieces) throws(MIMEParserError) -> Summary in
        try summarize(pieces, preferring: preference, textLimit: textLimit)
    }
    #expect(mismatch == nil)
    return try summarize([input[...]], preferring: preference, textLimit: textLimit)
}

private func summarize(
    _ text: String, preferring preference: MessageSummary.Preference = .plain, textLimit: Int = 1000
) throws -> Summary {
    try summarize(Array(text.utf8), preferring: preference, textLimit: textLimit)
}

/// A multipart of parts that are each a header, an empty line and a body.
private func multipart(_ subtype: String, _ parts: String...) -> String {
    let boundary = "\(subtype)-\(parts.count)-\(parts.reduce(0) { $0 + $1.utf8.count })"
    return "Content-Type: multipart/\(subtype); boundary=\"\(boundary)\"\r\n\r\n"
        + parts.map { "--\(boundary)\r\n\($0)\r\n" }.joined() + "--\(boundary)--\r\n"
}

private let plain = "Content-Type: text/plain\r\n\r\nplain"
private let html = "Content-Type: text/html\r\n\r\n<p>html"
private let pdf = "Content-Type: application/pdf; name=\"a.pdf\"\r\nContent-Transfer-Encoding: base64\r\n\r\nAAEC\r\nAwQ="

@Suite struct MessageSummaryTests {
    @Test func messageWithoutParts() throws {
        #expect(try summarize("Subject: x\r\n\r\nHi\r\n") == summarize("\r\nHi\r\n"))
        #expect(try summarize("\r\nHi\r\n").texts == ["plain:Hi\r\n"])
    }

    @Test func preferredVersionIsShown() throws {
        for (parts, preference, shown, other) in [
            ([plain, html], MessageSummary.Preference.plain, "plain:plain", "-|text/html|7"),
            ([html, plain], .plain, "plain:plain", "-|text/html|7"),
            ([plain, html], .html, "html:<p>html", "-|text/plain|5"),
            ([html, plain], .html, "html:<p>html", "-|text/plain|5"),
        ] {
            let summary = try summarize(multipart("alternative", parts[0], parts[1]), preferring: preference)
            #expect(summary.texts == [shown])
            #expect(summary.others == [other])
            #expect(summary.attachments == [])
        }
    }

    @Test func lastOfTheSameKindIsShown() throws {
        let summary = try summarize(multipart("alternative", "\r\none", "\r\ntwo"))
        #expect(summary.texts == ["plain:two"])
        #expect(summary.others == ["-|text/plain|3"])
    }

    @Test func onlyVersionThereIs() throws {
        #expect(try summarize(multipart("alternative", html)).texts == ["html:<p>html"])
    }

    /// A blank text must not keep the reader from the real one.
    @Test func blankVersionGivesWay() throws {
        let summary = try summarize(multipart("alternative", "\r\n \r\n", html))
        #expect(summary.texts == ["html:<p>html"])
        #expect(try summarize(multipart("alternative", "\r\n ")).texts == ["plain: "])
    }

    @Test func versionsWithPartsOfTheirOwn() throws {
        let image = "Content-Type: image/png\r\nContent-Disposition: inline\r\nContent-ID: <1>\r\n\r\nPNG"
        let related = multipart("alternative", plain, multipart("related", html, image))
        #expect(try summarize(related).texts == ["plain:plain"])
        let shown = try summarize(related, preferring: .html)
        #expect(shown.texts == ["html:<p>html"])
        #expect(shown.attachments == ["-|image/png|3"])
        #expect(shown.items.last?.isInline == true)

        // Attachments inside a version that isn't shown are still listed.
        let mixed = try summarize(multipart("alternative", plain, multipart("mixed", html, pdf, html)))
        #expect(mixed.texts == ["plain:plain"])
        #expect(mixed.others == ["-|text/html|7", "-|text/html|7"])
        #expect(mixed.attachments == ["a.pdf|application/pdf|5"])
        #expect(try summarize(multipart("alternative", plain, multipart("mixed", html, pdf, html)), preferring: .html).texts.count == 2)
    }

    @Test func nestedAlternatives() throws {
        let inner = multipart("alternative", plain, html)
        #expect(try summarize(multipart("alternative", html, inner)).texts == ["plain:plain"])
        #expect(try summarize(multipart("alternative", "\r\nfirst", inner)).texts == ["plain:plain"])
        #expect(try summarize(multipart("mixed", inner, inner)).texts == ["plain:plain", "plain:plain"])
    }

    @Test func allTextsOfAMixedMessageAreShown() throws {
        let summary = try summarize(multipart("mixed", plain, pdf, "\r\nafter"))
        #expect(summary.texts == ["plain:plain", "plain:after"])
        #expect(summary.attachments == ["a.pdf|application/pdf|5"])
    }

    @Test func attachmentsHaveNameTypeAndSize() throws {
        let summary = try summarize(multipart(
            "mixed",
            "Content-Type: text/plain\r\nContent-Disposition: attachment; filename=\"../../notes.txt\"\r\n\r\nnotes",
            "Content-Type: text/plain; name=log.txt\r\n\r\nlog",
            "Content-Type: text/calendar\r\n\r\nBEGIN",
            "Content-Type: text/plain\r\nContent-Transfer-Encoding: x-odd\r\n\r\n????",
            "Content-Type: image/\(String(repeating: "x", count: 128))\r\n\r\n",
            "Content-Type: a/b\r\nContent-Transfer-Encoding: quoted-printable\r\n\r\n=41=\r\nB"))
        #expect(summary.texts == [])
        #expect(summary.attachments == [
            "notes.txt|text/plain|5", "log.txt|text/plain|3", "-|text/calendar|5", "-|application/octet-stream|4",
            "-|application/octet-stream|0", "-|a/b|2",
        ])
        #expect(summary.items[3].issues.contains(.unknownEncoding))
    }

    /// Its text must not be taken for the message's own.
    @Test func attachedMessageIsOneAttachment() throws {
        let attached = "Subject: In\r\n" + multipart("mixed", "\r\ninner", pdf)
        let summary = try summarize(multipart("mixed", "Content-Type: message/rfc822; name=in.eml\r\n\r\n" + attached, "\r\nouter"))
        #expect(summary.texts == ["plain:outer"])
        #expect(summary.attachments == ["in.eml|message/rfc822|\(attached.utf8.count)"])
    }

    @Test func partsThatWereNotOpenedAreListed() throws {
        let summary = try summarize(multipart("mixed", "Content-Type: multipart/mixed\r\n\r\n--x\r\n\r\nhidden", plain))
        #expect(summary.attachments == ["-|multipart/mixed|13"])
        #expect(summary.items.last?.issues.contains(.unusableBoundary) == true)
    }

    @Test func issuesAndDamageAreKept() throws {
        let summary = try summarize("Content-Type: multipart/mixed; boundary=b\r\n\r\n--b\r\nContent-Transfer-Encoding: base64\r\n\r\nSGk\r\n--bx\r\n--b--")
        #expect(summary.items.count == 1)
        #expect(summary.items[0].isDamaged)
        #expect(summary.items[0].issues == .hiddenBoundary)
    }

    @Test func characterSets() throws {
        func text(_ charset: String, _ bytes: [UInt8]) throws -> [String] {
            try summarize(Array("Content-Type: text/plain\(charset)\r\n\r\n".utf8) + bytes).texts
        }
        #expect(try text("; charset=iso-8859-1", [0x63, 0xE9]) == ["plain:c\u{E9}"])
        #expect(try text("; charset=utf-8", [0x63, 0xC3, 0xA9]) == ["plain:c\u{E9}"])
        #expect(try text("", [0x63, 0xC3, 0xA9]) == ["plain:c\u{E9}?"])
        #expect(try text("", [0x63]) == ["plain:c"])
        #expect(try text("; charset=x-none", [0xE9]) == ["plain:\u{E9}?"])
        #expect(try summarize("Content-Transfer-Encoding: quoted-printable\r\n\r\nc=C3=A9").texts == ["plain:c\u{E9}?"])
    }

    @Test func textLimitIsExact() throws {
        #expect(try summarize("\r\n12345", textLimit: 5).texts == ["plain:12345"])
        let cut = try summarize("\r\n123456", textLimit: 5)
        #expect(cut.texts == ["plain:12345…"])
        #expect(cut.items[0].size == 6)
        // Never in the middle of a character.
        #expect(try summarize("Content-Type: text/plain; charset=utf-8\r\n\r\n1234\u{E9}", textLimit: 5).texts == ["plain:1234…"])
        #expect(try summarize("\r\n1", textLimit: 0).texts == ["plain:…"])
        // All shown texts share it, and one that isn't shown takes none.
        #expect(try summarize(multipart("mixed", "\r\n123", "\r\n456"), textLimit: 5).texts == ["plain:123", "plain:45…"])
        #expect(try summarize(multipart("alternative", html, plain), textLimit: 7).texts == ["plain:plain"])
    }

    /// 32 MiB of text and as much in an attachment.
    @Test(.timeLimit(.minutes(1))) func largeBodiesAreCountedNotKept() throws {
        var parser = MIMEParser()
        var summary = MessageSummary(textLimit: 1000)
        let piece = ByteBuffer(bytes: [UInt8](repeating: 0x61, count: 1 << 16))
        func feed(_ bytes: ByteBuffer) throws {
            var rest = bytes
            while !rest.isEmpty {
                rest.moveReaderIndex(forwardBy: rest.withReadableSpan { parser.append($0) })
                while let event = try parser.next() { summary.add(event, from: parser.buffer) }
            }
        }
        try feed(ByteBuffer("Content-Type: multipart/mixed; boundary=b\r\n\r\n--b\r\n\r\n"))
        for _ in 0..<512 { try feed(piece) }
        try feed(ByteBuffer("\r\n--b\r\nContent-Type: a/b\r\n\r\n"))
        for _ in 0..<512 { try feed(piece) }
        try feed(ByteBuffer("\r\n--b--"))
        parser.finish()
        while let event = try parser.next() { summary.add(event, from: parser.buffer) }
        let kept = summary.texts.map(\.utf8.readableBytes)
        let capacity = summary.texts.map(\.utf8.capacity)
        let sizes = summary.texts.map(\.item.size) + summary.attachments.map(\.size)
        #expect(kept == [1000])
        #expect(capacity[0] <= 4096)
        #expect(sizes == [32 << 20, 32 << 20])
    }
}
