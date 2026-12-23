import HTTPCore
import MailCore
import MailTestSupport
import Testing

/// Reads `text`, header lines that end in CRLF.
private func header(_ text: String) throws -> HeaderBlock {
    var reader = WireReader(limits: .init(lineLength: 1 << 20, blockSize: 0))
    var parser = HeaderParser(limits: .init(bytes: 1 << 22))
    let taken = ByteBuffer(bytes: Array(text.utf8)).withReadableSpan { reader.append($0) }
    #expect(taken == text.utf8.count)
    while let line = try reader.nextLine() { _ = try parser.add(line, from: reader.buffer) }
    return parser.header
}

private func contentType(_ value: String) throws -> ContentType {
    ContentType(in: try header("Content-Type: \(value)\r\n"))
}

private func disposition(_ value: String) throws -> ContentDisposition {
    try #require(ContentDisposition(in: header("Content-Disposition: \(value)\r\n")))
}

/// Parameters as `name=value`, with `(charset'language)` when they have one.
private func summary(_ parameters: MIMEParameters) -> [String] {
    parameters.all.map { parameter in
        func text(_ view: ByteView?) -> String { view?.string(in: parameters.bytes) ?? "" }
        let origin = parameter.charset == nil && parameter.language == nil
            ? "" : "(\(text(parameter.charset))'\(text(parameter.language)))"
        return text(parameter.name) + "=" + parameters.text(of: parameter) + origin
    }
}

private func name(_ type: ContentType) -> String { type.type.string(in: type.bytes) + "/" + type.subtype.string(in: type.bytes) }

@Suite struct ContentTypeTests {
    @Test(arguments: [
        ("text/plain", "text/plain", []),
        ("TEXT/Html; CharSet=UTF-8", "text/html", ["charset=UTF-8"]),
        ("text/plain; charset=us-ascii (Plain text)", "text/plain", ["charset=us-ascii"]),   // RFC 2045 section 5.1
        ("text/plain; charset=\"us-ascii\"", "text/plain", ["charset=us-ascii"]),
        ("(a (nested \\) one)) text (b) / (c) plain (d) ; (e) a (f) = (g) b (h)", "text/plain", ["a=b"]),
        ("multipart/mixed;\r\n boundary=\"gc0p4Jq0M:2Yt08j34c0p\"", "multipart/mixed", ["boundary=gc0p4Jq0M:2Yt08j34c0p"]),
        ("a/b; c=\"d;e=\\\"f\\\\ (g)\"; h=i", "a/b", ["c=d;e=\"f\\ (g)", "h=i"]),
        ("a/b; c=\"one\r\n two\"", "a/b", ["c=one two"]),
        ("a/b; c=\"\"", "a/b", ["c="]),
        ("a/b;; c=d;", "a/b", ["c=d"]),
        ("a/b; name=caf\u{E9}.txt", "a/b", ["name=caf\u{E9}.txt"]),
    ])
    func wellFormed(value: String, type: String, parameters: [String]) throws {
        let result = try contentType(value)
        #expect(name(result) == type)
        #expect(summary(result.parameters) == parameters)
        #expect(!result.isDoubtful)
        #expect(!result.isDefault)
    }

    @Test(arguments: [
        ("a/b; name=my file (1).pdf ; c=d", ["name=my file (1).pdf", "c=d"]),
        ("a/b; name=file(1;2).pdf; c=d", ["name=file(1;2).pdf", "c=d"]),
        ("a/b; boundary=----=_Part/1", ["boundary=----=_Part/1"]),
        ("a/b; c=\"never ends; d=e", ["c=never ends; d=e"]),
        ("a/b; c=\"ends in \\", ["c=ends in \\"]),
        ("a/b; c=d (never ends; e=f", ["c=d"]),
        ("a/b c=d", ["c=d"]),
        ("a/b; c=\"d\" e=f", ["c=d", "e=f"]),
        ("a/b; c=\"d\"x\"; e=f", ["c=d", "e=f"]),
        ("a/b; c; =d; \"e\"=f; g=h", ["g=h"]),
        ("a/b; c=; d=e", ["c=", "d=e"]),
        ("a/b/c; d=e", ["d=e"]),
        ("a/b; c=d\0", ["c=d\u{FFFD}"]),
    ])
    func malformedParametersAreReadAndDoubtful(value: String, parameters: [String]) throws {
        let result = try contentType(value)
        #expect(name(result) == "a/b")
        #expect(summary(result.parameters) == parameters)
        #expect(result.isDoubtful)
    }

    @Test func missingFieldIsTheDefault() throws {
        let plain = ContentType(in: try header("Subject: x\r\n"))
        #expect(name(plain) == "text/plain")
        #expect(plain.charset?.string(in: plain.bytes) == "us-ascii")
        #expect(plain.isDefault && !plain.isDoubtful)

        let digest = ContentType(in: try header("Subject: x\r\n"), default: .message)
        #expect(name(digest) == "message/rfc822")
        #expect(digest.parameters.all.isEmpty)
        #expect(digest.isDefault && !digest.isDoubtful)
    }

    @Test(arguments: ["", "text", "text/", "/plain", "; charset=utf-8", "text; charset=utf-8", "\"text\"/plain", "(text/plain", "text plain"])
    func unreadableFieldIsTheDefaultAndDoubtful(value: String) throws {
        let field = try header("Content-Type: \(value)\r\n")
        let plain = ContentType(in: field)
        #expect(name(plain) == "text/plain")
        #expect(summary(plain.parameters) == ["charset=us-ascii"])
        #expect(plain.isDefault && plain.isDoubtful)
        #expect(name(ContentType(in: field, default: .message)) == "message/rfc822")
    }

    @Test func aFieldInADigestIsUsed() throws {
        #expect(name(ContentType(in: try header("Content-Type: text/html\r\n"), default: .message)) == "text/html")
    }

    @Test(arguments: [
        "Content-Type: a/b\r\nContent-Type: c/d\r\n", "Content-Type : a/b\r\n", "Content-Type: a/b\n\r\n", "Content-Type: a/b\r \r\n",
    ])
    func ambiguousFieldsAreDoubtful(text: String) throws {
        let result = ContentType(in: try header(text))
        #expect(name(result) == "a/b")
        #expect(result.isDoubtful)
    }

    @Test func matchesAndNamedParameters() throws {
        let type = try contentType("Multipart/Mixed; BOUNDARY=x; charset=y")
        #expect(type.matches("multipart") && type.matches("multipart", "mixed"))
        #expect(!type.matches("multipart", "digest") && !type.matches("text"))
        #expect(type.boundary?.string(in: type.bytes) == "x")
        #expect(type.charset?.string(in: type.bytes) == "y")
        #expect(try contentType("text/html").charset == nil)
    }
}

@Suite struct ExtendedParameterTests {
    /// The examples of RFC 2231 sections 3, 4 and 4.1.
    @Test(arguments: [
        ("message/external-body; access-type=URL;\r\n URL*0=\"ftp://\";\r\n URL*1=\"cs.utk.edu/pub/moore/bulk-mailer/bulk-mailer.tar\"",
         ["access-type=URL", "url=ftp://cs.utk.edu/pub/moore/bulk-mailer/bulk-mailer.tar"]),
        ("application/x-stuff;\r\n title*=us-ascii'en-us'This%20is%20%2A%2A%2Afun%2A%2A%2A",
         ["title=This is ***fun***(us-ascii'en-us)"]),
        ("application/x-stuff;\r\n title*0*=us-ascii'en'This%20is%20even%20more%20;\r\n title*1*=%2A%2A%2Afun%2A%2A%2A%20;\r\n title*2=\"isn't it!\"",
         ["title=This is even more ***fun*** isn't it!(us-ascii'en)"]),
    ])
    func rfc2231Examples(value: String, parameters: [String]) throws {
        let result = try contentType(value)
        #expect(summary(result.parameters) == parameters)
        #expect(!result.isDoubtful)
    }

    @Test(arguments: [
        ("n*1=b; n*0=a; n*2=c", ["n=abc"]),                            // any order
        ("n*0*=utf-8''%C3; n*1*=%A9", ["n=\u{E9}(utf-8')"]),            // a character cut in two
        ("n*=ISO-8859-1''%E9%A3", ["n=\u{E9}\u{A3}(ISO-8859-1')"]),
        ("n*=''a%20b", ["n=a b"]),
        ("n*=utf-8''a'b", ["n=a'b(utf-8')"]),
        ("n*0*=utf-8''a%20; n*1=b%20", ["n=a b%20(utf-8')"]),           // only sections with * are encoded
        ("n=a%20b", ["n=a%20b"]),
        ("N*0=a; n*1=b; m=c", ["n=ab", "m=c"]),
    ])
    func wellFormed(value: String, parameters: [String]) throws {
        let result = try contentType("a/b; " + value)
        #expect(summary(result.parameters) == parameters)
        #expect(!result.isDoubtful)
    }

    @Test(arguments: [
        ("n=a; n=b", ["n=a"]), ("n=a; N=a", ["n=a"]), ("n*=''a; n*=''b", ["n=a"]), ("n*0=a; n*0=x; n*1=b", ["n=ab"]),
        ("n=a; n*=''b", ["n=b"]), ("n=a; n*0=b; n*1=c", ["n=bc"]), ("n*0=a; n*=''b", ["n=b"]),
        ("n*0=a; n*2=c", ["n=a"]), ("n*1=b", []), ("n*1=b; n=a", ["n=a"]),
        ("n*00=a", []), ("n*0=a; n*01=b", ["n=a"]), ("n*x=a", []), ("n**=a", []), ("n*0*x=a", []), ("*0=a", []),
        ("n*99999999999999999999=a", []),
        ("n*=a%20b", ["n=a b"]), ("n*=utf-8'a%20b", ["n=utf-8'a b"]), ("n*=''%zz%4", ["n=%zz%4"]),
        ("n*=\"utf-8''a%20b\"", ["n=a b(utf-8')"]), ("n*0=a; n*1*=%20b", ["n=a b"]),
    ])
    func repeatedOrDamagedIsDoubtful(value: String, parameters: [String]) throws {
        let result = try contentType("a/b; " + value)
        #expect(summary(result.parameters) == parameters)
        #expect(result.isDoubtful)
    }

    @Test func bytesAndCharacterSetStayAvailable() throws {
        let parameters = try contentType("a/b; n*=Shift_JIS'ja'%83%65").parameters
        let parameter = try #require(parameters.first(named: "N"))
        #expect(parameter.charset?.string(in: parameters.bytes) == "Shift_JIS")
        #expect(parameter.language?.string(in: parameters.bytes) == "ja")
        #expect(parameters.bytes.withSpan(of: parameter.value) { span in span.indices.map { span[$0] } } == [0x83, 0x65])
        #expect(parameters.text(of: parameter) == "\u{30C6}")
    }

    @Test func limitsAreExact() throws {
        let limit = MIMEParameters.limit
        let exact = try contentType("a/b; n*0=x" + (1..<limit).map { "; n*\($0)=x" }.joined())
        #expect(summary(exact.parameters) == ["n=" + String(repeating: "x", count: limit)])
        #expect(!exact.isDoubtful)
        let over = try contentType("a/b" + (0...limit).map { "; p\($0)=x" }.joined())
        #expect(over.parameters.all.count == limit)
        #expect(over.isDoubtful)

        let longest = String(repeating: "n", count: MIMEParameters.nameLimit)
        #expect(try summary(contentType("a/b; \(longest)=1").parameters) == [longest + "=1"])
        #expect(try contentType("a/b; \(longest)n=1").parameters.all.isEmpty)
    }

    /// Each would take minutes if the work grew with the square of the length.
    @Test(.timeLimit(.minutes(1)), arguments: [
        "; n=x", "; n*0=x", "; n", ";", "=", "(", "()", "(;a=b", "\"", "\\", "; a=\"", "; a=b(", "; a=(;)x", "'", "; n*=''%4", " ", "; a= b",
    ])
    func hostileFieldsAreReadInLinearTime(unit: String) throws {
        let long = String(repeating: unit, count: 1_000_000 / unit.utf8.count)
        for start in ["", "a/b", "a/b; n=", "a/b; n*=", "a/b; n=\""] {
            #expect(try contentType(start + long).parameters.all.count <= MIMEParameters.limit)
            #expect(try disposition(start + long).parameters.all.count <= MIMEParameters.limit)
        }
    }

    /// Any bytes in any order: nothing traps, and names for saving stay safe.
    @Test(.timeLimit(.minutes(1))) func randomFieldsNeverTrap() throws {
        let pieces = ["a", "/", ";", "=", "\"", "\\", "(", ")", "*", "0", "1", "'", "%", "%2F", "%00", "%2E", " ", "\r\n ", "n", "\u{E9}", "utf-8''", "..", "\0", ":"]
        var state: UInt64 = 19
        func next(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int(state >> 33) % bound
        }
        for _ in 0..<5_000 {
            let value = (0..<next(30)).map { _ in pieces[next(pieces.count)] }.joined()
            let type = try contentType("a/b; name" + value)
            let shown = try disposition(value)
            if let name = AttachmentName(disposition: shown, type: type) { AttachmentNameTests.expectSafe(name.forSaving) }
        }
    }
}

@Suite struct ContentDispositionTests {
    @Test(arguments: [
        ("inline", ContentDisposition.Kind.inline, [], false),
        ("INLINE; filename=a.txt", .inline, ["filename=a.txt"], false),
        ("attachment; filename=genome.jpeg;\r\n modification-date=\"Wed, 12 Feb 1997 16:29:51 -0500\"", .attachment,
         ["filename=genome.jpeg", "modification-date=Wed, 12 Feb 1997 16:29:51 -0500"], false),   // RFC 2183 section 3
        ("form-data; name=x", .attachment, ["name=x"], false),
        ("", .attachment, [], true),
        ("filename=\"a.txt\"", .attachment, ["filename=a.txt"], true),
        ("; filename=a.txt", .attachment, ["filename=a.txt"], true),
        ("attachment filename=a.txt", .attachment, ["filename=a.txt"], true),
        ("inline=x", .attachment, ["inline=x"], true),
    ])
    func reads(value: String, kind: ContentDisposition.Kind, parameters: [String], isDoubtful: Bool) throws {
        let result = try disposition(value)
        #expect(result.kind == kind)
        #expect(summary(result.parameters) == parameters)
        #expect(result.isDoubtful == isDoubtful)
    }

    @Test func missingAndRepeated() throws {
        #expect(ContentDisposition(in: try header("Subject: x\r\n")) == nil)
        let twice = try #require(ContentDisposition(in: header("Content-Disposition: inline\r\nContent-Disposition: attachment\r\n")))
        #expect(twice.kind == .inline && twice.isDoubtful)
    }
}

@Suite struct ContentTransferEncodingTests {
    @Test(arguments: [
        ("base64", TransferDecoder.Encoding.base64, false, false), ("BASE64 (comment)", .base64, false, false),
        ("Quoted-Printable", .quotedPrintable, false, false),
        ("7bit", .identity, false, false), ("8BIT", .identity, false, false), ("binary", .identity, false, false),
        ("base64;", .base64, false, true), ("base64 x", .base64, false, true), ("", .identity, false, true),
        ("x-uuencode", .identity, true, true), ("base6", .identity, true, true), ("\"base64\"", .identity, true, true),
    ])
    func reads(value: String, decoding: TransferDecoder.Encoding, isUnknown: Bool, isDoubtful: Bool) throws {
        let result = ContentTransferEncoding(in: try header("Content-Transfer-Encoding: \(value)\r\n"))
        #expect(result.decoding == decoding)
        #expect(result.isUnknown == isUnknown)
        #expect(result.isDoubtful == isDoubtful)
    }

    @Test func missingAndRepeated() throws {
        let missing = ContentTransferEncoding(in: try header("Subject: x\r\n"))
        #expect(missing.decoding == .identity && !missing.isUnknown && !missing.isDoubtful)
        let twice = ContentTransferEncoding(in: try header("Content-Transfer-Encoding: base64\r\nContent-Transfer-Encoding: 7bit\r\n"))
        #expect(twice.decoding == .base64 && twice.isDoubtful)
    }
}

@Suite struct AttachmentNameTests {
    /// What must hold for every name, whatever was sent.
    static func expectSafe(_ name: String) {
        let scalars = Array(name.unicodeScalars)
        #expect(!scalars.isEmpty && name.utf8.count <= AttachmentName.maximumLength)
        #expect(!scalars.contains { "/\\:<>\"|?*".unicodeScalars.contains($0) || $0.value < 0x20 || (0x7F...0x9F).contains($0.value) })
        #expect(!scalars.contains { $0.properties.generalCategory == .format })
        #expect(scalars.first != "." && scalars.first != " " && scalars.first != "-" && scalars.last != "." && scalars.last != " ")
        #expect(AttachmentName.safeName(for: name).utf8.elementsEqual(name.utf8), "cleaning again changes it")
    }

    @Test(arguments: [
        ("report.pdf", "report.pdf"), ("caf\u{E9} \u{1F600}.txt", "caf\u{E9} \u{1F600}.txt"), ("archive.tar.gz", "archive.tar.gz"),
        // Paths
        ("../../etc/passwd", "passwd"), ("/etc/passwd", "passwd"), ("..\\..\\evil.exe", "evil.exe"), ("C:\\Windows\\evil.exe", "evil.exe"),
        ("C:evil.exe", "evil.exe"), ("\\\\server\\share\\a.txt", "a.txt"), ("a/b\\c.txt", "c.txt"), ("dir/", "dir"), ("a/..", "attachment"),
        ("..", "attachment"), (".", "attachment"), ("", "attachment"), ("///", "attachment"), ("C:\\", "attachment"), ("   ", "attachment"),
        ("a/\u{338}b", "\u{338}b"),   // a combining mark on the separator
        ("..\u{2215}..\u{FF0F}a", "_.._a"), ("\u{FF0E}\u{FF0E}", "__"), ("a\u{2024}exe", "a_exe"),
        // Ends
        (".bashrc", "bashrc"), ("...a", "a"), (". .a", "a"), ("evil.exe.", "evil.exe"), ("evil.exe . ", "evil.exe"),
        ("-rf", "_rf"), ("~root", "_root"), (".\u{200B}.", "attachment"),
        // Invisible characters
        ("a\0b\r\n\t\u{7F}\u{85}c.txt", "abc.txt"), ("invoice\u{202E}fdp.exe", "invoicefdp.exe"), ("a\u{2066}\u{200F}\u{FEFF}\u{AD}\u{3164}b", "ab"),
        ("invoice.pdf          .exe", "invoice.pdf .exe"), ("a\u{A0}\u{3000}\u{202F}b", "a b"), ("a\u{2028}b\u{2029}c", "abc"),
        // Windows
        ("a.txt:stream", "a.txt_stream"), ("Re: <hi>?.eml", "Re_ _hi__.eml"), ("NUL", "_NUL"), ("con.txt", "_con.txt"), ("aux .a.b", "_aux .a.b"),
        ("COM1.log", "_COM1.log"), ("lpt\u{B2}", "_lpt\u{B2}"), ("COM10", "COM10"), ("common.txt", "common.txt"), ("dir/CONIN$", "_CONIN$"),
        ("a\u{E000}b", "a_b"),
    ])
    func safeNames(original: String, safe: String) {
        let name = AttachmentName(original)
        #expect(name.forSaving.utf8.elementsEqual(safe.utf8), "got \(name.forSaving.debugDescription)")
        #expect(name.original.utf8.elementsEqual(original.utf8))
        Self.expectSafe(name.forSaving)
    }

    @Test func longNamesAreCutBeforeTheExtension() {
        let limit = AttachmentName.maximumLength
        let exact = String(repeating: "a", count: limit - 4) + ".pdf"
        #expect(AttachmentName.safeName(for: exact) == exact)
        #expect(AttachmentName.safeName(for: "a" + exact) == exact)
        // Never inside a character: 196 bytes hold 65 of three bytes.
        #expect(AttachmentName.safeName(for: String(repeating: "\u{20AC}", count: 300) + ".pdf") == String(repeating: "\u{20AC}", count: 65) + ".pdf")
        #expect(AttachmentName.safeName(for: "a." + String(repeating: "b", count: 300)) == "a." + String(repeating: "b", count: limit - 2))
        #expect(AttachmentName.safeName(for: String(repeating: "a", count: limit - 5) + ". b" + String(repeating: "c", count: 99) + ".pdf").hasSuffix("a.pdf"))
        for unit in ["a", ".", " ", "/", "a/", "\u{301}", ". ", "\u{202E}", "C:"] {
            Self.expectSafe(AttachmentName.safeName(for: String(repeating: unit, count: 300_000)))
        }
    }

    @Test(arguments: [
        ("attachment; filename=a.txt", "a/b; name=b.txt", "a.txt"),
        ("attachment", "a/b; name=b.txt", "b.txt"),
        ("attachment; filename=\"\"", "a/b; name=b.txt", "b.txt"),
        ("attachment; name=c.txt", "a/b; filename=d.txt", nil),
        ("attachment; filename*=utf-8''..%2F..%2Fa%00%E2%82%AC.txt", "a/b", "a\u{20AC}.txt"),
        ("attachment; filename*0*=utf-8''..%2; filename*1*=Fa.txt", "a/b", "%2Fa.txt"),   // an escape cut in two isn't one
        ("attachment; filename*0=\"../\"; filename*1=\"../a.txt\"", "a/b", "a.txt"),
        ("attachment; filename=\"C:\\\\temp\\\\a.txt\"", "a/b", "a.txt"),
        ("attachment; filename=\"C:\\temp\\a.txt\"", "a/b", "tempa.txt"),   // backslashes that weren't escaped
    ])
    func comesFromTheHeaders(shown: String, type: String, expected: String?) throws {
        let name = try AttachmentName(disposition: disposition(shown), type: contentType(type))
        #expect(name?.forSaving == expected)
    }

    @Test func originalIsKeptApart() throws {
        let name = try #require(try AttachmentName(disposition: disposition("attachment; filename=\"../a\\b\""), type: contentType("a/b")))
        #expect(name.original == "../ab")
        #expect(name.forSaving == "ab")
        #expect(try AttachmentName(disposition: nil, type: contentType("a/b")) == nil)
    }

    @Test(arguments: [
        ("\"=?utf-8?Q?caf=C3=A9.txt?=\"", "caf\u{E9}.txt"), ("=?utf-8?Q?caf=C3=A9.txt?=", "caf\u{E9}.txt"),
        ("\"=?iso-8859-1?Q?caf=E9?= =?utf-8?B?LnR4dA==?=\"", "caf\u{E9}.txt"),
        // Decoding must not bring back what cleaning removes.
        ("\"=?utf-8?B?Li4vLi4vZXZpbC5zaA==?=\"", "evil.sh"),            // ../../evil.sh
        ("\"=?utf-8?Q?a=00=0D=0Ab=E2=80=AEtxt.exe?=\"", "a\u{FFFD}\u{FFFD}\u{FFFD}btxt.exe"),
    ])
    func encodedWordsAreDecodedBeforeCleaning(value: String, forSaving: String) throws {
        let name = try #require(try AttachmentName(disposition: disposition("attachment; filename=" + value), type: contentType("a/b")))
        #expect(name.forSaving == forSaving)
    }

    @Test func extendedNamesUseTheirCharacterSet() throws {
        for (value, expected) in [
            ("windows-1252''%80.txt", "\u{20AC}.txt"), ("shift_jis''%93%FA%96%7B.txt", "\u{65E5}\u{672C}.txt"),
            // Percent encoding is the only encoding here, so this isn't an encoded word.
            ("utf-8''%3D%3Futf-8%3FQ%3Fa%3F%3D", "=_utf-8_Q_a_="),
            ("utf-8''%2E%2E%2Fx", "x"),
        ] {
            let name = try #require(try AttachmentName(disposition: disposition("attachment; filename*=" + value), type: contentType("a/b")))
            #expect(name.forSaving == expected)
        }
    }
}
