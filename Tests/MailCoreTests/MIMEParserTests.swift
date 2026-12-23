import HTTPCore
import MailCore
import MailTestSupport
import Testing

/// The events of a message, with the pieces of each body joined.
private struct ParsedMessage: Equatable, Sendable {
    struct Part: Equatable, Sendable {
        var depth: Int
        var type: String
        var content: MIMEPart.Content
        var startIssues: MIMEIssues
        var bodyOffset: Int
        var body: [UInt8] = []
        var size = -1
        var issues: MIMEIssues = []

        var text: String { String(decoding: body, as: UTF8.self) }
    }

    var parts: [Part] = []
    /// `+0 +1 -1 -0` for a message with one part.
    var order: [String] = []
    var issues: MIMEIssues = []
}

/// Parses pieces, checking that events come in a valid order.
private func parseMessage(_ pieces: [ArraySlice<UInt8>], limits: MIMELimits = MIMELimits(headerLineLength: 1000)) throws(MIMEParserError) -> ParsedMessage {
    var parser = MIMEParser(limits: limits)
    var result = ParsedMessage()
    var open: [Int] = []
    func takeEvents() throws(MIMEParserError) {
        while let event = try parser.next() {
            switch event {
            case .partStarted(let part):
                #expect(part.index == result.parts.count && part.depth == open.count)
                open.append(part.index)
                result.order.append("+\(part.index)")
                result.parts.append(.init(
                    depth: part.depth, type: part.type.type.string(in: part.type.bytes) + "/" + part.type.subtype.string(in: part.type.bytes),
                    content: part.content, startIssues: part.issues, bodyOffset: part.bodyOffset))
            case .body(let view):
                #expect(!view.isEmpty && open.last == result.parts.count - 1)
                parser.buffer.withSpan(of: view) { bytes in
                    for index in bytes.indices { result.parts[result.parts.count - 1].body.append(bytes[index]) }
                }
            case .partEnded(let end):
                #expect(open.popLast() == end.index && end.depth == open.count)
                result.order.append("-\(end.index)")
                result.parts[end.index].size = end.bodySize
                result.parts[end.index].issues = end.issues
            }
        }
    }
    for piece in pieces {
        var rest = piece
        while !rest.isEmpty {
            let taken = ByteBuffer(bytes: rest).withReadableSpan { parser.append($0) }
            #expect(taken > 0)
            rest = rest.dropFirst(taken)
            try takeEvents()
        }
    }
    parser.finish()
    try takeEvents()
    #expect(open.isEmpty)
    #expect(parser.buffer.capacity == parser.capacity)
    result.issues = parser.issues
    return result
}

/// Parses with every cut, which must all agree, and checks sizes and offsets against the input.
private func parseEveryWay(_ input: [UInt8], limits: MIMELimits = MIMELimits(headerLineLength: 1000)) throws -> ParsedMessage {
    let mismatch = SplitCheck.mismatch(in: input) { (pieces) throws(MIMEParserError) -> ParsedMessage in
        try parseMessage(pieces, limits: limits)
    }
    #expect(mismatch == nil)
    let message = try parseMessage([input[...]], limits: limits)
    for part in message.parts where part.content == .bytes {
        #expect(part.size == part.body.count)
        #expect(Array(input[part.bodyOffset..<(part.bodyOffset + part.size)]) == part.body)
    }
    #expect(message.issues == message.parts.reduce(into: MIMEIssues()) { $0.formUnion($1.issues) })
    #expect(message.parts.allSatisfy { $0.issues.isSuperset(of: $0.startIssues) })
    return message
}

private func parseEveryWay(_ text: String, limits: MIMELimits = MIMELimits(headerLineLength: 1000)) throws -> ParsedMessage {
    try parseEveryWay(Array(text.utf8), limits: limits)
}

/// A header for a multipart, with its empty line.
private func multipart(_ boundary: String, _ subtype: String = "mixed") -> String {
    "Content-Type: multipart/\(subtype); boundary=\"\(boundary)\"\r\n\r\n"
}

private func bodies(_ message: ParsedMessage) -> [String] { message.parts.filter { $0.content == .bytes }.map(\.text) }

@Suite struct MIMEStructureTests {
    @Test func messageWithoutParts() throws {
        let message = try parseEveryWay("Subject: Hi\r\n\r\nOne\r\n\r\n--two\r\n")
        #expect(message.order == ["+0", "-0"])
        #expect(message.parts[0].type == "text/plain")
        #expect(message.parts[0].text == "One\r\n\r\n--two\r\n")
        #expect(message.parts[0].bodyOffset == 15)
        #expect(message.issues == [])
    }

    @Test(arguments: [("", ""), ("\r\n", ""), ("A: 1", ""), ("A: 1\r\n", ""), ("A: 1\r\n\r\n", ""), ("\r\nx", "x"), ("\r\n\r\n", "\r\n"), ("\r\n\r", "\r")])
    func smallestMessages(input: String, body: String) throws {
        let message = try parseEveryWay(input)
        #expect(message.order == ["+0", "-0"])
        #expect(message.parts[0].text == body)
        #expect(message.issues == [])
    }

    /// The example of RFC 2046 section 5.1.1.
    @Test func exampleOfTheStandard() throws {
        let message = try parseEveryWay("""
            From: Ana <ana@example.com>\r
            MIME-Version: 1.0\r
            Content-type: multipart/mixed; boundary="simple boundary"\r
            \r
            This is the preamble.  It is to be ignored.\r
            \r
            --simple boundary\r
            \r
            This is implicitly typed plain US-ASCII text.\r
            It does NOT end with a linebreak.\r
            --simple boundary\r
            Content-type: text/plain; charset=us-ascii\r
            \r
            This is explicitly typed plain US-ASCII text.\r
            It DOES end with a linebreak.\r
            \r
            --simple boundary--\r
            \r
            This is the epilogue.  It is also to be ignored.\r

            """)
        #expect(message.order == ["+0", "+1", "-1", "+2", "-2", "-0"])
        #expect(bodies(message) == [
            "This is implicitly typed plain US-ASCII text.\r\nIt does NOT end with a linebreak.",
            "This is explicitly typed plain US-ASCII text.\r\nIt DOES end with a linebreak.\r\n",
        ])
        #expect(message.issues == [.textBeforeParts, .textAfterParts])
    }

    @Test func nestedMultiparts() throws {
        let message = try parseEveryWay(
            multipart("out") + "--out\r\n" + multipart("in", "alternative") + "--in\r\n\r\na\r\n--in\r\n\r\nb\r\n--in--\r\n\r\n--out\r\n\r\nc\r\n--out--\r\n")
        #expect(message.order == ["+0", "+1", "+2", "-2", "+3", "-3", "-1", "+4", "-4", "-0"])
        #expect(message.parts.map(\.depth) == [0, 1, 2, 2, 1])
        #expect(bodies(message) == ["a", "b", "c"])
        #expect(message.issues == [])
    }

    @Test(arguments: [
        ("--b\r\n\r\nx", ["x"]), ("--b\r\n\r\nx\r\n", ["x\r\n"]), ("--b\r\n\r\nx\r\n--b", ["x", ""]),
        ("--b\r\n\r\nx\r\n--", ["x\r\n--"]), ("--b\r\n\r\nx\r\n--b-", ["x\r\n--b-"]),
    ])
    func missingFinalBoundary(body: String, expected: [String]) throws {
        let message = try parseEveryWay(multipart("b") + body)
        #expect(bodies(message) == expected)
        #expect(message.parts[0].issues.contains(.missingEnd))
        #expect(!message.parts[1].issues.contains(.missingEnd))
    }

    @Test func finalBoundaryMayEndTheInput() throws {
        let message = try parseEveryWay(multipart("b") + "--b\r\n\r\nx\r\n--b--")
        #expect(bodies(message) == ["x"])
        #expect(message.issues == [])
    }

    /// An outer boundary ends everything inside, also in a header.
    @Test(arguments: ["--in\r\n\r\nx", "--in\r\nSubject: x", "--in", "x"])
    func outerBoundaryEndsInnerParts(inner: String) throws {
        let message = try parseEveryWay(
            multipart("out") + "--out\r\n" + multipart("in") + inner + "\r\n--out\r\n\r\nlast\r\n--out--")
        #expect(message.parts.last?.text == "last")
        #expect(message.parts.last?.depth == 1)
        #expect(message.parts[1].issues.contains(.missingEnd))
        #expect(!message.parts[0].issues.contains(.missingEnd))
    }

    @Test func boundariesThatArePrefixesOfEachOther() throws {
        for (outer, inner) in [("b", "bc"), ("bc", "b"), ("b", "b-"), ("b", "b b")] {
            let message = try parseEveryWay(
                multipart(outer) + "--\(outer)\r\n" + multipart(inner) + "--\(inner)\r\n\r\nx\r\n--\(inner)--\r\n--\(outer)\r\n\r\ny\r\n--\(outer)--")
            #expect(message.order == ["+0", "+1", "+2", "-2", "-1", "+3", "-3", "-0"], "\(outer) \(inner)")
            #expect(bodies(message) == ["x", "y"])
            #expect(message.issues == [])
        }
    }

    /// `--b--` is the end of `b` or the start of a part of `b--`.
    @Test(arguments: [("b", "b"), ("b", "b--"), ("b--", "b")])
    func ambiguousBoundariesAreReported(outer: String, inner: String) throws {
        let message = try parseEveryWay(
            multipart(outer) + "--\(outer)\r\n" + multipart(inner) + "--\(inner)\r\n\r\nx\r\n--\(inner)--\r\n--\(outer)--\r\n")
        #expect(message.parts[1].startIssues == .doubtfulBoundary)
        #expect(bodies(message) == ["x"])
    }

    @Test func spacesAfterABoundary() throws {
        let message = try parseEveryWay(multipart("b") + "--b \t\r\n\r\nx\r\n--b--  \r\n")
        #expect(bodies(message) == ["x"])
        #expect(message.issues == [])
    }

    @Test func emptyParts() throws {
        let message = try parseEveryWay(multipart("b") + "--b\r\n--b\r\n\r\n--b\r\nA: 1\r\n--b\r\nA: 1\r\n\r\n\r\n--b--")
        #expect(bodies(message) == ["", "", "", ""])
        #expect(message.parts.dropFirst().allSatisfy { $0.size == 0 })
        #expect(message.issues == [])
    }

    @Test func multipartWithoutParts() throws {
        #expect(try parseEveryWay(multipart("b")).issues == [.missingEnd, .noParts])
        #expect(try parseEveryWay(multipart("b") + "text").issues == [.missingEnd, .noParts, .textBeforeParts])
        #expect(try parseEveryWay(multipart("b") + "--b--").issues == [.noParts])
    }

    @Test func attachedMessage() throws {
        let inner = "Subject: In\r\n" + multipart("in") + "--in\r\n\r\nx\r\n--in--\r\n"
        let message = try parseEveryWay(
            multipart("out") + "--out\r\nContent-Type: message/rfc822\r\n\r\n" + inner + "\r\n--out\r\n\r\ny\r\n--out--")
        #expect(message.order == ["+0", "+1", "+2", "+3", "-3", "-2", "-1", "+4", "-4", "-0"])
        #expect(message.parts[1].content == .message)
        #expect(message.parts[1].size == inner.utf8.count)
        #expect(bodies(message) == ["x", "y"])
        #expect(message.issues == [])
    }

    @Test func emptyAttachedMessage() throws {
        for body in ["", "\r\n"] {
            let message = try parseEveryWay(multipart("b") + "--b\r\nContent-Type: message/rfc822\r\n\(body)--b--")
            #expect(message.order == ["+0", "+1", "-1", "-0"])
            #expect(message.parts[1].size == 0)
        }
    }

    @Test func partsOfADigestAreMessages() throws {
        let message = try parseEveryWay(multipart("b", "digest") + "--b\r\n\r\nSubject: x\r\n\r\ntext\r\n--b--")
        #expect(message.parts.map(\.type) == ["multipart/digest", "message/rfc822", "text/plain"])
        #expect(bodies(message) == ["text"])
    }
}

@Suite struct MIMEBodyTests {
    /// Every byte but the CRLF before the boundary arrives, whatever the line endings.
    @Test(arguments: [
        "\r\n", "\r\n\r\n", "\r", "\n", "\r\r\n", "a\r", "a\n", "\n\r", "a\rb\nc\r\nd", "\0", "--", "-", "--\r\n--", "a--b", " --b", "\r\n--c\r\n",
    ])
    func bytesAreExact(body: String) throws {
        let message = try parseEveryWay(multipart("b") + "--b\r\n\r\n\(body)\r\n--b--\r\n")
        #expect(bodies(message) == [body])
        #expect(message.issues == [])
    }

    /// Lines far longer than the buffer, as in binary parts.
    @Test(arguments: [997, 998, 999, 5000, 100_000])
    func longLinesAreExact(length: Int) throws {
        var bytes = [UInt8](repeating: 0x78, count: length)
        bytes[0] = 0x2D
        bytes[1] = 0x2D
        let input = Array((multipart("b") + "--b\r\n\r\n").utf8) + bytes + Array("\r\n--b--".utf8)
        for size in [input.count, 4096, 1009, 7] {
            let pieces = stride(from: 0, to: input.count, by: size).map { input[$0..<min($0 + size, input.count)] }
            let message = try parseMessage(pieces)
            #expect(message.parts[1].body == bytes)
            #expect(message.issues == [])
        }
    }

    /// Every byte value in random order, with many near misses.
    @Test func randomBinaryIsExact() throws {
        var random = SystemRandomNumberGenerator()
        for _ in 0..<300 {
            var body: [UInt8] = []
            for _ in 0..<Int.random(in: 0..<60, using: &random) {
                switch Int.random(in: 0..<6, using: &random) {
                case 0: body += [0x0D]
                case 1: body += [0x0A]
                case 2: body += [0x0D, 0x0A]
                case 3: body += Array("--".utf8)
                case 4: body += Array("--B".utf8)
                default: body.append(.random(in: 0...255, using: &random))
                }
            }
            let input = Array((multipart("bbbb") + "--bbbb\r\n\r\n").utf8) + body + Array("\r\n--bbbb--".utf8)
            let pieceSize = Int.random(in: 1...9, using: &random)
            let pieces = stride(from: 0, to: input.count, by: pieceSize).map { input[$0..<min($0 + pieceSize, input.count)] }
            #expect(try parseMessage(pieces).parts[1].body == body)
        }
    }

    /// Input of random structure gives the same events however it is cut, and never crashes.
    @Test(.timeLimit(.minutes(1))) func randomStructure() throws {
        let words = [
            "--a", "--b", "--", "-", "\r\n", "\r\n", "\r\n", "\r", "\n", " ", "x", "\r\n--a\r\n", "\r\n--b\r\n", "\r\n--a--\r\n", "--b--",
            multipart("a"), multipart("b"), "Content-Type: message/rfc822\r\n\r\n", "\r\n--a\r\n" + multipart("b"),
        ]
        var random = SystemRandomNumberGenerator()
        for _ in 0..<150 {
            let text = multipart("a") + (0..<12).map { _ in words.randomElement(using: &random)! }.joined()
            _ = try parseEveryWay(text)
        }
    }
}

@Suite struct MIMEIssueTests {
    @Test(arguments: [
        "--bx", "--b x", "--b--x", "--b-", "--b -- ", "a\n--b", "a\r--b", "a\n--b--", "--b\n", "--b\rx",
        "--b" + String(repeating: " ", count: 996),
    ])
    func hiddenBoundary(line: String) throws {
        let message = try parseEveryWay(multipart("b") + "--b\r\n\r\n\(line)\r\nx\r\n--b--")
        #expect(bodies(message) == ["\(line)\r\nx"])
        #expect(message.parts[1].issues == .hiddenBoundary)
        #expect(message.parts[0].issues == [])
    }

    @Test func boundaryLineLimitIsExact() throws {
        let line = "--b" + String(repeating: " ", count: 995)
        #expect(bodies(try parseEveryWay(multipart("b") + "\(line)\r\n\r\nx\r\n--b--")) == ["x"])
    }

    @Test func hiddenBoundaryInAHeader() throws {
        for line in ["A: 1\n--b", "--bx: 1"] {
            let message = try parseEveryWay(multipart("b") + "--b\r\n\(line)\r\n\r\nx\r\n--b--")
            #expect(message.parts[1].startIssues.contains(.hiddenBoundary))
            #expect(bodies(message) == ["x"])
        }
    }

    @Test func boundaryAfterTheEnd() throws {
        let message = try parseEveryWay(multipart("b") + "--b\r\n\r\nx\r\n--b--\r\n--b\r\n\r\nsecret\r\n--b--")
        #expect(bodies(message) == ["x"])
        #expect(message.issues == [.boundaryAfterEnd, .textAfterParts])
    }

    @Test(arguments: [
        ("multipart/mixed", MIMEIssues.unusableBoundary),
        ("multipart/mixed; boundary=\"\"", .unusableBoundary),
        ("multipart/mixed; boundary=\"  \"", .unusableBoundary),
        ("multipart/mixed; boundary*=us-ascii''b%0D%0A", .unusableBoundary),
        ("multipart/mixed; boundary=" + String(repeating: "b", count: 201), .unusableBoundary),
    ])
    func unusableBoundary(type: String, issue: MIMEIssues) throws {
        let message = try parseEveryWay("Content-Type: \(type)\r\n\r\n--b\r\n\r\nx\r\n--b--")
        #expect(message.parts.count == 1)
        #expect(message.parts[0].startIssues.contains(issue))
        #expect(message.parts[0].text == "--b\r\n\r\nx\r\n--b--")
    }

    @Test(arguments: [
        ("boundary=\"b \"", "b"), ("boundary=\"b!\"", "b!"), ("boundary*=us-ascii''b", "b"), ("boundary*=''b", "b"),
        ("boundary*0=b; boundary*1=c", "bc"),
        ("boundary=" + String(repeating: "b", count: 71), String(repeating: "b", count: 71)),
        ("boundary=" + String(repeating: "b", count: 200), String(repeating: "b", count: 200)),
    ])
    func doubtfulBoundary(parameter: String, boundary: String) throws {
        let message = try parseEveryWay("Content-Type: multipart/mixed; \(parameter)\r\n\r\n--\(boundary)\r\n\r\nx\r\n--\(boundary)--")
        #expect(message.parts[0].startIssues.contains(.doubtfulBoundary))
        #expect(bodies(message) == ["x"])
    }

    @Test func longestBoundaryOfTheStandard() throws {
        let boundary = String(repeating: "b", count: 70)
        #expect(try parseEveryWay(multipart(boundary) + "--\(boundary)\r\n\r\nx\r\n--\(boundary)--").issues == [])
    }

    @Test func unknownEncodingIsNotOpened() throws {
        for type in ["multipart/mixed; boundary=b", "message/rfc822", "text/plain"] {
            var parser = MIMEParser()
            let input = ByteBuffer(bytes: Array("Content-Type: \(type)\r\nContent-Transfer-Encoding: x-odd\r\n\r\n--b\r\n\r\nx".utf8))
            _ = input.withReadableSpan { parser.append($0) }
            guard case .partStarted(let part)? = try parser.next() else { Issue.record("no part"); return }
            #expect(part.isUntyped && part.content == .bytes)
            #expect(part.issues.contains(.unknownEncoding))
        }
    }

    @Test(arguments: ["base64", "quoted-printable"])
    func encodedContainers(encoding: String) throws {
        let field = "Content-Transfer-Encoding: \(encoding)\r\n"
        let parts = try parseEveryWay(field + multipart("b") + "--b\r\n\r\nx\r\n--b--")
        #expect(bodies(parts) == ["x"])
        #expect(parts.issues == .encodedContainer)

        let attached = try parseEveryWay(field + "Content-Type: message/rfc822\r\n\r\nU3ViamVjdDogeA==")
        #expect(bodies(attached) == ["U3ViamVjdDogeA=="])
        #expect(attached.issues == .encodedContainer)
    }

    @Test(arguments: [
        ("Content-Type: text/plain\r\nContent-Type: text/html\r\n", MIMEIssues.doubtfulHeader),
        (" Content-Type: text/html\r\n", .malformedHeader), ("A : 1\r\n", .malformedHeader),
        ("A: 1\nContent-Type: text/html\r\n", .malformedHeader), ("no field\r\n", .malformedHeader), ("A: \0\r\n", .malformedHeader),
    ])
    func unusualHeaders(header: String, issue: MIMEIssues) throws {
        let message = try parseEveryWay(header + "\r\nx")
        #expect(message.issues == issue)
        #expect(message.parts[0].type == "text/plain")
    }
}

@Suite struct MIMELimitTests {
    /// Multiparts inside each other, with boundaries `b0`, `b1` and so on, and one text.
    static func nested(_ levels: Int, text: String = "x") -> String {
        (0..<levels).map { multipart("b\($0)") + "--b\($0)\r\n" }.joined() + "\r\n\(text)"
            + (0..<levels).reversed().map { "\r\n--b\($0)--" }.joined()
    }

    @Test func nestingLimitIsExact() throws {
        let limits = MIMELimits(nesting: 3, headerLineLength: 1000)
        let allowed = try parseEveryWay(Self.nested(3), limits: limits)
        #expect(allowed.issues == [])
        #expect(bodies(allowed) == ["x"])

        // The innermost multipart is passed on as it is.
        let deeper = try parseEveryWay(Self.nested(4), limits: limits)
        #expect(deeper.parts.count == 4)
        #expect(deeper.parts[3].issues.contains(.tooDeep))
        #expect(deeper.parts[3].text == "--b3\r\n\r\nx\r\n--b3--")
        #expect(deeper.parts[0].issues == [])
    }

    @Test func attachedMessagesCountAsLevels() throws {
        let input = String(repeating: "Content-Type: message/rfc822\r\n\r\n", count: 5)
        let message = try parseEveryWay(input, limits: MIMELimits(nesting: 2, headerLineLength: 1000))
        #expect(message.parts.map(\.content) == [.message, .message, .bytes])
        #expect(message.parts[2].issues == .tooDeep)
    }

    @Test func partLimitIsExact() throws {
        let limits = MIMELimits(parts: 4, headerLineLength: 1000)
        func input(_ parts: Int) -> String { multipart("b") + String(repeating: "--b\r\n\r\nx\r\n", count: parts) + "--b--" }
        #expect(try parseEveryWay(input(3), limits: limits).parts.count == 4)
        #expect(throws: MIMEParserError.tooManyParts(limit: 4)) { try parseMessage([Array(input(4).utf8)[...]], limits: limits) }

        let attached = String(repeating: "Content-Type: message/rfc822\r\n\r\n", count: 4) + "A: 1\r\n\r\n"
        #expect(throws: MIMEParserError.tooManyParts(limit: 4)) { try parseMessage([Array(attached.utf8)[...]], limits: limits) }
    }

    @Test func headerLimitsAreExact() throws {
        let limits = MIMELimits(headerLineLength: 10, header: HeaderLimits(bytes: 24, fields: 3))
        #expect(try parseEveryWay("A: 4567890\r\nB: 4567890\r\n\r\n", limits: limits).parts.count == 1)
        for (input, error) in [
            ("A: 45678901\r\n\r\n", MIMEParserError.headerLineTooLong(limit: 10)), ("A: 45678901", .headerLineTooLong(limit: 10)),
            ("A: 4567890\r\nB: 4567890\r\nC\r\n\r\n", .header(.tooManyBytes(limit: 24))),
            ("A:\r\nB:\r\nC:\r\nD:\r\n\r\n", .header(.tooManyFields(limit: 3))),
        ] {
            let mismatch = SplitCheck.mismatch(in: Array(input.utf8)) { (pieces) throws(MIMEParserError) -> ParsedMessage in
                try parseMessage(pieces, limits: limits)
            }
            #expect(mismatch == nil)
            #expect(throws: error) { try parseMessage([Array(input.utf8)[...]], limits: limits) }
        }
    }

    @Test func errorsAreRepeated() throws {
        var parser = MIMEParser(limits: MIMELimits(headerLineLength: 4))
        let input = ByteBuffer("123456")
        _ = input.withReadableSpan { parser.append($0) }
        for _ in 0..<2 { #expect(throws: MIMEParserError.headerLineTooLong(limit: 4)) { try parser.next() } }
    }

    /// 64 MiB in one attachment, and as many parts as allowed, through a buffer that never grows.
    @Test(.timeLimit(.minutes(1))) func memoryDoesNotDependOnSize() throws {
        var parser = MIMEParser()
        let capacity = parser.buffer.capacity
        #expect(capacity == 2 * (64 * 1024 + 2))
        var received = 0
        var largestView = 0
        func feed(_ bytes: ByteBuffer) throws {
            var rest = bytes
            while !rest.isEmpty {
                rest.moveReaderIndex(forwardBy: rest.withReadableSpan { parser.append($0) })
                while let event = try parser.next() {
                    guard case .body(let view) = event else { continue }
                    received += view.length
                    largestView = max(largestView, view.length)
                }
                #expect(parser.buffer.capacity == capacity)
                #expect(parser.buffer.readableBytes <= 1002)
            }
        }
        try feed(ByteBuffer(bytes: Array((multipart("b") + "--b\r\n\r\n").utf8)))
        // Without line endings, then with them.
        for unit in ["0123456789abcdef", "0123456789abcd\r\n"] {
            let piece = ByteBuffer(bytes: Array(String(repeating: unit, count: 4096).utf8))
            for _ in 0..<512 { try feed(piece) }
        }
        #expect(received >= (64 << 20) - 2)
        #expect(largestView <= capacity)
        for _ in 0..<998 { try feed(ByteBuffer("\r\n--b\r\n\r\nx")) }
        parser.finish()
        while try parser.next() != nil {}
        #expect(parser.partCount == 1000)
        #expect(received == (64 << 20) + 998)
    }

    /// At the deepest nesting and with the worst lines, twice the message is twice the work.
    @Test(.timeLimit(.minutes(1))) func workIsLinear() throws {
        let levels = 20
        // Long boundaries that differ only at their end.
        let long = String(repeating: "b", count: 197)
        let names = (0..<levels).map { long + String($0 + 100) }
        let start = names.map { multipart($0) + "--\($0)\r\n" }.joined() + "\r\n"
        func work(_ line: String, _ count: Int, pieceSize: Int) throws -> (work: Int, bytes: Int) {
            var parser = MIMEParser()
            let input = Array((start + String(repeating: line, count: count * 200 / line.utf8.count + 1)).utf8)
            for index in stride(from: 0, to: input.count, by: pieceSize) {
                let piece = ByteBuffer(bytes: input[index..<min(index + pieceSize, input.count)])
                #expect(piece.withReadableSpan { parser.append($0) } == piece.readableBytes)
                while try parser.next() != nil {}
            }
            return (parser.bytesExamined, input.count)
        }
        for line in ["--\(long)999\r\n", "--\(long)\n", "--\n", "--\r\n", "\n", "\r", "--" + String(repeating: "x", count: 990)] {
            for pieceSize in [1, 1000] {
                let one = try work(line, 50, pieceSize: pieceSize)
                let two = try work(line, 100, pieceSize: pieceSize)
                #expect(two.work <= 2 * one.work + 2000, "\(line.prefix(4).debugDescription) \(pieceSize)")
                #expect(two.work <= two.bytes * (levels * 2 + 6))
            }
        }
    }
}
