import Foundation
import HTTPCore
import MailCore
import MailTestSupport
import Testing

/// How much to test. The variables are for the longer run and for repeating a failure.
private enum Run {
    private static func number(_ name: String) -> UInt64? { ProcessInfo.processInfo.environment[name].flatMap { UInt64($0) } }

    static let normalRounds = 100
    /// Damaged versions of each fixture.
    static let rounds = Int(number("MALFORMED_ROUNDS") ?? UInt64(normalRounds))
    static let seed = number("MALFORMED_SEED") ?? 23
    /// Prints every round before it runs, to find the one that crashes.
    static let isTraced = number("MALFORMED_TRACE") != nil
    static let timeLimit = rounds <= normalRounds ? 1 : 24 * 60

    /// Every round has its own generator, so it gives the same input however many others run.
    static func generator(_ fixture: String, _ round: Int) -> SeededGenerator {
        var state = seed
        for byte in fixture.utf8 { state = (state ^ UInt64(byte)) &* 0x100_0000_01B3 }
        return SeededGenerator(state: state &+ UInt64(round) &* 0xD6E8_FEB8_6659_FD93)
    }

    static func label(_ fixture: String, _ round: Int) -> String { "seed \(seed), fixture \"\(fixture)\", round \(round)" }

    static func trace(_ label: String) {
        if isTraced { FileHandle.standardError.write(Data("\(label)\n".utf8)) }
    }
}

/// Collects what went wrong with one input, so that it is reported once with its seed.
private struct Findings {
    var problems: [String] = []

    mutating func expect(_ holds: Bool, _ problem: @autoclosure () -> String) {
        if !holds, problems.count < 10 { problems.append(problem()) }
    }
}

private func array(_ buffer: ByteBuffer) -> [UInt8] { buffer.withReadableSpan { span in span.indices.map { span[$0] } } }

private func isUTF8(_ bytes: [UInt8]) -> Bool { String(validating: bytes, as: UTF8.self) != nil }

// MARK: - Checks of each parser

/// Lines, counted blocks and header fields.
private struct LineReading: Equatable, Sendable {
    var lines: [WireReader.Line] = []
    var texts: [[UInt8]] = []
    var block: [UInt8] = []
    var end = "all read"
}

extension Findings {
    /// Reads lines with a counted block after line `blockAfter`.
    mutating func readLines(
        _ pieces: [ArraySlice<UInt8>], limits: WireReader.Limits, blockAfter: Int, blockSize: Int
    ) -> LineReading {
        var reader = WireReader(limits: limits)
        var reading = LineReading()
        var appended = 0
        func isFailure(_ error: WireReaderError) -> Bool { reading.end == "\(error)" }
        for piece in pieces {
            var rest = piece
            while !rest.isEmpty {
                let taken = ByteBuffer(bytes: rest).withReadableSpan { reader.append($0) }
                expect(taken > 0, "WireReader took nothing")
                guard taken > 0 else { return reading }
                appended += taken
                rest = rest.dropFirst(taken)
                do throws(WireReaderError) {
                    while true {
                        if let view = reader.nextBlockPiece() {
                            reading.block += reader.buffer.withSpan(of: view) { span in span.indices.map { span[$0] } }
                            continue
                        }
                        guard reader.blockRemaining == 0, var line = try reader.nextLine() else { break }
                        expect(line.bytes.length <= limits.lineLength, "a line is over its limit")
                        reading.texts.append(reader.buffer.withSpan(of: line.bytes) { span in span.indices.map { span[$0] } })
                        // Where it was in the buffer depends on the cuts.
                        line.bytes.offset = 0
                        reading.lines.append(line)
                        if reading.lines.count == blockAfter { try reader.beginBlock(size: blockSize) }
                    }
                } catch {
                    reading.end = "\(error)"
                    return reading
                }
                expect(reader.buffer.capacity == reader.capacity, "WireReader's buffer grew")
                expect(reader.bytesExamined <= appended, "WireReader searched bytes twice")
            }
        }
        return reading
    }

    /// Reads one header with small limits, and checks its fields.
    mutating func readHeader(_ input: [UInt8], limits: HeaderLimits) {
        var reader = WireReader(limits: .init(lineLength: 998, blockSize: 0))
        var parser = HeaderParser(limits: limits)
        var rest = input[...]
        reading: while !rest.isEmpty {
            rest = rest.dropFirst(ByteBuffer(bytes: rest.prefix(500)).withReadableSpan { reader.append($0) })
            do {
                while let line = try reader.nextLine() {
                    if try parser.add(line, from: reader.buffer) { break reading }
                }
            } catch {
                break   // what was read until then still counts
            }
        }
        expect(parser.header.bytes.readableBytes <= limits.bytes, "the header is over its size limit")
        expect(parser.header.fields.count <= limits.fields, "the header is over its field limit")
        expect(parser.header.fields.allSatisfy { $0.lineCount <= limits.linesPerField }, "a field is over its line limit")
        check(parser.header)
    }

    /// Runs every parser of header values on every field, whatever its name is.
    mutating func check(_ header: HeaderBlock) {
        for field in header.fields {
            var buffer = ByteBuffer()
            header.appendValue(of: field, to: &buffer)
            let value = array(buffer)
            expect(value.count <= field.rawValue.length, "unfolding made a value longer")
            checkEncodedWords(value)
            checkAddresses(value)
        }
        for type in [ContentType(in: header), ContentType(in: header, default: .message)] {
            expect(!type.type.isEmpty && !type.subtype.isEmpty, "an empty type")
            check(type.parameters)
        }
        let disposition = ContentDisposition(in: header)
        if let disposition { check(disposition.parameters) }
        let encoding = ContentTransferEncoding(in: header)
        expect(!encoding.isUnknown || encoding.decoding == .identity && encoding.isDoubtful, "an unknown encoding is decoded")
        if let name = AttachmentName(disposition: disposition, type: ContentType(in: header)) { checkSafe(name.forSaving) }
        checkThread(header)
    }

    mutating func checkEncodedWords(_ value: [UInt8]) {
        var output = ByteBuffer()
        _ = ByteBuffer(bytes: value).withReadableSpan { EncodedWords.decode($0, into: &output) }
        let text = array(output)
        expect(isUTF8(text), "decoded header text isn't UTF-8")
        expect(!text.contains { $0 == 0x0D || $0 == 0x0A || $0 == 0 }, "decoded header text has a line break or NUL")
        expect(text.count <= 6 * value.count, "\(value.count) bytes of header became \(text.count)")
    }

    mutating func checkAddresses(_ value: [UInt8]) {
        func parse(_ bytes: [UInt8], _ limits: AddressList.Limits = .init()) -> AddressList {
            ByteBuffer(bytes: bytes).withReadableSpan { AddressList(parsing: $0, limits: limits) }
        }
        let list = parse(value)
        for mailbox in list.mailboxes {
            let address = mailbox.address
            expect(!address.localPart.isEmpty && !address.domain.isEmpty, "an address with an empty half")
            expect(address.localPart.count + address.domain.count < 254, "an address over its limit")
            guard list.doubts.isEmpty else { continue }
            // An address without doubts must mean the same to whoever reads it next.
            let again = parse(Array(address.description.utf8))
            expect(again.doubts.isEmpty && again.mailboxes.map(\.address) == [address], "\(address) is read back as another address")
        }
        let limits = AddressList.Limits(bytes: 200, mailboxes: 2, commentDepth: 1)
        let limited = parse(value, limits)
        expect(limited.mailboxes.count <= 2, "an address list is over its limit")
        expect(limited.doubts.contains(.overLimit) || limited == list, "a limit changed an address list without a doubt")
        expect(value.count <= 200 || limited.items.isEmpty && limited.doubts == .overLimit, "a long address list was read")
    }

    mutating func check(_ parameters: MIMEParameters) {
        expect(parameters.all.count <= MIMEParameters.limit, "too many parameters")
        for parameter in parameters.all {
            expect(1...MIMEParameters.nameLimit ~= parameter.name.length, "a parameter's name is over its limit")
            let text = parameters.text(of: parameter)
            expect(text.utf8.count <= 6 * parameter.value.length, "a parameter's text is much longer than its value")
        }
    }

    mutating func checkSafe(_ name: String) {
        let scalars = Array(name.unicodeScalars)
        expect(!scalars.isEmpty && name.utf8.count <= AttachmentName.maximumLength, "a file name of \(name.utf8.count) bytes")
        expect(!scalars.contains { "/\\:<>\"|?*".unicodeScalars.contains($0) }, "a separator in a file name")
        expect(!scalars.contains { [.control, .format].contains($0.properties.generalCategory) }, "an invisible character in a file name")
        expect(![".", " ", "-", "~"].contains(scalars.first) && ![".", " "].contains(scalars.last), "a bad end of a file name")
        expect(AttachmentName.safeName(for: name).utf8.elementsEqual(name.utf8), "cleaning a file name again changes it")
    }

    mutating func checkThread(_ header: HeaderBlock) {
        guard let thread = try? ReplyThread(replyingTo: header) else { return }
        expect(thread.references.count <= ReplyThread.referenceLimit && thread.references.last == thread.parent, "bad references")
        for identifier in thread.references {
            expect((try? MessageID(identifier.description)) == identifier, "an identifier can't be written")
        }
    }

    /// Runs every transfer decoder on `input`, whole and in pieces.
    mutating func checkDecoders(_ input: [UInt8], _ pieces: [ArraySlice<UInt8>]) {
        for encoding in [TransferDecoder.Encoding.base64, .quotedPrintable, .identity] {
            func decode(_ pieces: [ArraySlice<UInt8>]) -> (bytes: [UInt8], isDamaged: Bool) {
                var decoder = TransferDecoder(encoding)
                var output = ByteBuffer()
                for piece in pieces {
                    let before = output.readableBytes
                    ByteBuffer(bytes: piece).withReadableSpan { decoder.decode($0, into: &output) }
                    expect(output.readableBytes - before <= TransferDecoder.maximumOutput(for: piece.count), "\(encoding) wrote too much")
                }
                decoder.finish(into: &output)
                return (array(output), decoder.isDamaged)
            }
            let (whole, cut) = (decode([input[...]]), decode(pieces))
            expect(whole == cut, "\(encoding) depends on the cuts")
            expect(whole.bytes.count <= input.count, "\(encoding) output is longer than its input")
        }
    }

    /// Converts `input` from a character set, whole and in pieces.
    mutating func checkCharset(_ name: String, _ input: [UInt8], _ pieces: [ArraySlice<UInt8>]) {
        let charset = ByteBuffer(bytes: name.utf8).withReadableSpan { Charset(name: $0) }
        func convert(_ pieces: [ArraySlice<UInt8>]) -> [UInt8] {
            var converter = CharsetConverter(from: charset)
            var output = ByteBuffer()
            for piece in pieces { ByteBuffer(bytes: piece).withReadableSpan { converter.convert($0, into: &output) } }
            converter.finish(into: &output)
            return array(output)
        }
        let whole = convert([input[...]])
        expect(whole == convert(pieces), "\(name) depends on the cuts")
        expect(isUTF8(whole), "\(name) gave invalid UTF-8")
        expect(whole.count <= 6 * input.count + 6, "\(input.count) bytes of \(name) became \(whole.count)")
    }
}

// MARK: - Whole messages

/// Everything ``MIMEParser`` and ``MessageSummary`` say about a message.
private struct MessageReading: Equatable, Sendable {
    struct Part: Equatable, Sendable {
        var depth: Int
        var type: String
        var content: MIMEPart.Content
        var isDecoded: Bool
        var bodyOffset: Int
        var body: [UInt8] = []
        var end: MIMEPartEnd?
    }

    var parts: [Part] = []
    var issues: MIMEIssues = []
    var texts: [[UInt8]] = []
    var shown: [MessageSummary.Item] = []
    var others: [MessageSummary.Item] = []
    var attachments: [MessageSummary.Item] = []
}

extension Findings {
    static let textLimit = 700

    /// Parses a message in pieces, checking the limits on the way.
    mutating func readMessage(_ pieces: [ArraySlice<UInt8>], limits: MIMELimits) throws(MIMEParserError) -> MessageReading {
        var parser = MIMEParser(limits: limits)
        var summary = MessageSummary(textLimit: Self.textLimit)
        var reading = MessageReading()
        var open: [Int] = []
        var appended = 0

        func takeEvents() throws(MIMEParserError) {
            defer { checkParser() }
            while let event = try parser.next() {
                summary.add(event, from: parser.buffer)
                switch event {
                case .partStarted(let part):
                    expect(part.index == reading.parts.count && part.depth == open.count, "a part starts in the wrong place")
                    expect(part.depth <= limits.nesting, "parts are nested too deep")
                    expect(part.header.bytes.readableBytes <= limits.header.bytes, "a part's header is over its limit")
                    open.append(part.index)
                    let type = part.type.type.string(in: part.type.bytes) + "/" + part.type.subtype.string(in: part.type.bytes)
                    reading.parts.append(.init(
                        depth: part.depth, type: type, content: part.content, isDecoded: part.encoding.decoding != .identity,
                        bodyOffset: part.bodyOffset))
                    check(part.header)
                case .body(let view):
                    expect(!view.isEmpty && open.last == reading.parts.count - 1, "a body in the wrong place")
                    let bytes = parser.buffer.withSpan(of: view) { span in span.indices.map { span[$0] } }
                    reading.parts[reading.parts.count - 1].body += bytes
                case .partEnded(let end):
                    expect(open.popLast() == end.index && end.depth == open.count, "a part ends in the wrong place")
                    reading.parts[end.index].end = end
                }
            }
        }
        func checkParser() {
            expect(parser.partCount <= limits.parts, "too many parts")
            expect(parser.buffer.capacity == parser.capacity, "MIMEParser's buffer grew")
            // Every open multipart may compare its boundary with each line, forwards and again when found.
            expect(parser.bytesExamined <= (2 * limits.nesting + 6) * appended, "\(parser.bytesExamined) bytes examined of \(appended)")
        }

        for piece in pieces {
            var rest = piece
            while !rest.isEmpty {
                let taken = ByteBuffer(bytes: rest).withReadableSpan { parser.append($0) }
                expect(taken > 0, "MIMEParser took nothing")
                guard taken > 0 else { return reading }
                appended += taken
                rest = rest.dropFirst(taken)
                try takeEvents()
            }
        }
        parser.finish()
        try takeEvents()
        expect(open.isEmpty, "a part never ended")

        reading.issues = parser.issues
        for text in summary.texts {
            reading.texts.append(array(text.utf8))
            reading.shown.append(text.item)
        }
        reading.attachments = summary.attachments
        reading.others = summary.otherVersions
        return reading
    }

    /// Checks a reading against the message it came from.
    mutating func check(_ reading: MessageReading, of input: [UInt8]) {
        for part in reading.parts {
            guard let end = part.end else { continue }
            expect(part.bodyOffset >= 0 && end.bodySize >= 0 && part.bodyOffset + end.bodySize <= input.count, "a body outside the message")
            guard part.content == .bytes, part.bodyOffset + end.bodySize <= input.count else { continue }
            expect(part.body.elementsEqual(input[part.bodyOffset..<(part.bodyOffset + end.bodySize)]), "a body isn't what the message has")
        }

        expect(reading.texts.reduce(0) { $0 + $1.count } <= Self.textLimit, "the text is over its limit")
        expect(reading.texts.allSatisfy(isUTF8), "a text isn't UTF-8")
        let items = reading.shown + reading.others + reading.attachments
        // Every part is listed once, except multiparts and what is inside attached messages.
        var expected: [Int] = []
        var skipped: Int?
        for (index, part) in reading.parts.enumerated() {
            if let depth = skipped, part.depth > depth { continue }
            skipped = part.content == .message ? part.depth : nil
            if part.content != .parts { expected.append(index) }
        }
        expect(items.map(\.part).sorted() == expected, "the summary lists \(items.map(\.part)), not \(expected)")
        for item in items {
            guard reading.parts.indices.contains(item.part), let end = reading.parts[item.part].end else { continue }
            let isDecoded = reading.parts[item.part].isDecoded && reading.parts[item.part].content == .bytes
            expect(isDecoded ? item.size <= end.bodySize : item.size == end.bodySize, "part \(item.part) has the wrong size")
            expect(item.issues == end.issues, "part \(item.part) lost its issues")
            expect(item.type.utf8.count <= 255, "a long type")
            if let name = item.name { checkSafe(name) }
        }
    }

    /// Runs every parser on `input`, whole and in random pieces.
    mutating func checkEverything(_ input: [UInt8], using random: inout SeededGenerator) {
        let pieces = Damage.pieces(of: input, using: &random)

        let limits = WireReader.Limits(lineLength: [20, 100, 998].randomElement(using: &random)!, blockSize: 300)
        let blockAfter = Int.random(in: 1...10, using: &random)
        let blockSize = Int.random(in: 0...301, using: &random)
        let lines = readLines([input[...]], limits: limits, blockAfter: blockAfter, blockSize: blockSize)
        expect(readLines(pieces, limits: limits, blockAfter: blockAfter, blockSize: blockSize) == lines, "lines depend on the cuts")

        let isStrict = Bool.random(using: &random)
        let header = isStrict ? HeaderLimits(bytes: 300, fields: 5, linesPerField: 2) : HeaderLimits()
        readHeader(input, limits: header)
        checkDecoders(input, pieces)
        checkCharset(Self.charsets.randomElement(using: &random)!, input, pieces)

        let messageLimits = isStrict
            ? MIMELimits(nesting: 2, parts: 5, headerLineLength: 200, header: header) : MIMELimits(nesting: 6, headerLineLength: 2000)
        var results: [Result<MessageReading, MIMEParserError>] = []
        for pieces in [[input[...]], pieces] {
            do throws(MIMEParserError) { results.append(.success(try readMessage(pieces, limits: messageLimits))) } catch { results.append(.failure(error)) }
        }
        expect(results[0] == results[1], "the message depends on the cuts")
        if case .success(let reading) = results[0] { check(reading, of: input) }
    }

    private static let charsets = [
        "utf-8", "us-ascii", "iso-8859-15", "windows-1252", "x-unknown", "koi8-r", "shift_jis", "euc-jp", "iso-2022-jp", "iso-2022-kr",
        "gb18030", "big5", "euc-kr", "hz-gb-2312", "utf-7", "utf-16", "utf-16le", "utf-32",
    ]
}

// MARK: - Tests

/// Damaged messages never crash a parser, exceed a limit or read differently when cut differently.
///
/// To repeat a failure, set `MALFORMED_SEED` to its seed and `MALFORMED_ROUNDS` above its round. After
/// a crash, set `MALFORMED_TRACE=1` too and add `--no-parallel` to `swift test`: the last line printed then
/// names the fixture and round.
@Suite struct MalformedMessageTests {
    /// Each fixture has the fault it is named for, and reads the same for every cut.
    @Test(.timeLimit(.minutes(Run.timeLimit)), arguments: MalformedFixture.all)
    func fixtures(fixture: MalformedFixture) throws {
        var findings = Findings()
        let limits = MIMELimits(nesting: 6, headerLineLength: 1000)
        let reading = try findings.readMessage([fixture.bytes[...]], limits: limits)
        findings.check(reading, of: fixture.bytes)
        #expect(reading.parts.count == fixture.parts)
        #expect(reading.issues == fixture.issues)
        let mismatch = SplitCheck.mismatch(in: fixture.bytes) { (pieces) throws(MIMEParserError) -> MessageReading in
            try findings.readMessage(pieces, limits: limits)
        }
        #expect(mismatch == nil)
        #expect(findings.problems == [])
    }

    @Test(.timeLimit(.minutes(Run.timeLimit)), arguments: MalformedFixture.all)
    func damagedFixtures(fixture: MalformedFixture) {
        damage(fixture.bytes, named: fixture.name)
    }

    /// What we write ourselves comes back exactly, and is then damaged too.
    @Test(.timeLimit(.minutes(Run.timeLimit))) func writtenMessages() throws {
        var message = try Self.message(text: "Hello\n--=_b1\nFrom here caf\u{E9}\n")
        message.attachments = [
            try OutgoingAttachment(name: "caf\u{E9} plan.pdf", type: "application/pdf", byteCount: 200),
            try OutgoingAttachment(name: "empty", type: "a/b", byteCount: 0),
        ]
        let written = try Self.write(message, contents: [(0..<200).map { UInt8($0) }, []])
        damage(written, named: "written")
    }

    private func damage(_ bytes: [UInt8], named name: String) {
        for round in 0..<Run.rounds {
            let label = Run.label(name, round)
            Run.trace(label)
            var random = Run.generator(name, round)
            var findings = Findings()
            findings.checkEverything(Damage.apply(to: bytes, using: &random), using: &random)
            if !findings.problems.isEmpty {
                Issue.record("\(label): \(findings.problems.joined(separator: "; "))")
                return
            }
        }
    }

    // MARK: Written messages

    private static func message(text: String) throws -> OutgoingMessage {
        OutgoingMessage(
            from: try OutgoingMailbox(name: "Ana Ruiz", address: "ana@example.com"), to: [try OutgoingMailbox(address: "ben@example.org")],
            subject: "Plan for caf\u{E9}", text: text)
    }

    private static func write(_ message: OutgoingMessage, contents: [[UInt8]]) throws -> [UInt8] {
        let stamp = try MessageStamp(secondsSinceEpoch: 1_798_020_000, messageID: MessageID("<m1@example.com>"), boundary: "=_b1")
        var writer = try MessageWriter(message, stamp: stamp)
        var output = ByteBuffer()
        var step = try writer.start(into: &output)
        while case .attachment(let index) = step {
            try ByteBuffer(bytes: contents[index]).withReadableSpan { span throws(MessageError) in try writer.write(span, into: &output) }
            step = try writer.endAttachment(into: &output)
        }
        return array(output)
    }

    /// Random texts and attachments, read back with ``MIMEParser``.
    @Test(.timeLimit(.minutes(Run.timeLimit))) func writtenMessagesAreReadBack() throws {
        let words = ["\n", "\n", " ", "--=_b1", "--=_b1--", "--", "=", "From ", ".", "a", "caf\u{E9}", "\u{65E5}", "\t", "Content-Type: text/html\n\n"]
        for round in 0..<Run.rounds {
            let label = Run.label("written and read back", round)
            Run.trace(label)
            var random = Run.generator("written and read back", round)
            let text = (0..<Int.random(in: 0...40, using: &random)).map { _ in words.randomElement(using: &random)! }.joined()
            let contents = (0..<Int.random(in: 0...4, using: &random)).map { _ in
                let bytes = (0..<Int.random(in: 0...200, using: &random)).map { _ in UInt8.random(in: 0...255, using: &random) }
                return Bool.random(using: &random) ? bytes : Array("\r\n--=_b1\r\n\r\n".utf8) + bytes
            }
            var message = try Self.message(text: text)
            message.attachments = try contents.enumerated().map { index, content in
                try OutgoingAttachment(name: "\(index) caf\u{E9}.bin", type: "application/x-\(index)", byteCount: content.count)
            }
            let bytes = try Self.write(message, contents: contents)

            var parser = MIMEParser()
            var summary = MessageSummary(textLimit: 1 << 16)
            var bodies: [[UInt8]] = []
            var decoder = TransferDecoder(.identity)
            func takeEvents() throws {
                while let event = try parser.next() {
                    summary.add(event, from: parser.buffer)
                    switch event {
                    case .partStarted(let part) where part.content == .bytes:
                        decoder = TransferDecoder(part.encoding.decoding)
                        bodies.append([])
                    case .body(let view):
                        var output = ByteBuffer()
                        parser.buffer.withSpan(of: view) { decoder.decode($0, into: &output) }
                        bodies[bodies.count - 1] += array(output)
                    default: break
                    }
                }
            }
            for piece in Damage.pieces(of: bytes, using: &random) {
                #expect(ByteBuffer(bytes: piece).withReadableSpan { parser.append($0) } == piece.count)
                try takeEvents()
            }
            parser.finish()
            try takeEvents()

            var expected = text.split(separator: "\n", omittingEmptySubsequences: false).joined(separator: "\r\n")
            if !text.isEmpty, !text.hasSuffix("\n") { expected += "\r\n" }
            #expect(parser.issues == [], "\(label)")
            #expect(bodies == [Array(expected.utf8)] + contents, "\(label)")
            #expect(summary.texts.map { array($0.utf8) } == [Array(expected.utf8)], "\(label)")
            #expect(summary.attachments.map(\.name) == message.attachments.map(\.name), "\(label)")
            #expect(summary.attachments.map(\.size) == contents.map(\.count), "\(label)")
            #expect(summary.attachments.allSatisfy { !$0.isDamaged }, "\(label)")
        }
    }

    // MARK: Growth

    /// Twice the message is at most twice the work, counted in bytes examined.
    @Test(.timeLimit(.minutes(Run.timeLimit)), arguments: MalformedFixture.all)
    func workGrowsWithTheMessage(fixture: MalformedFixture) throws {
        func work(_ copies: Int) throws -> (parser: Int, reader: Int) {
            // The fixture as it is, then its bytes again and again as whatever they become there.
            let input = fixture.bytes + Array(repeating: [0x0D, 0x0A] + fixture.bytes, count: copies).joined()
            var parser = MIMEParser()
            var reader = WireReader(limits: .init(lineLength: 2000, blockSize: 0))
            for start in stride(from: 0, to: input.count, by: 1000) {
                let piece = ByteBuffer(bytes: input[start..<min(start + 1000, input.count)])
                #expect(piece.withReadableSpan { parser.append($0) } == piece.readableBytes)
                while try parser.next() != nil {}
                #expect(piece.withReadableSpan { reader.append($0) } == piece.readableBytes)
                while try reader.nextLine() != nil {}
            }
            return (parser.bytesExamined, reader.bytesExamined)
        }
        let (one, two) = (try work(10), try work(20))
        #expect(two.parser <= 2 * one.parser)
        #expect(two.reader <= 2 * one.reader)
    }

    /// Large hostile values, for the parsers that don't count their work. One that takes quadratic
    /// time doesn't end within the time limit.
    @Test(.timeLimit(.minutes(Run.timeLimit)), arguments: [
        "=?x?Q?a?= =?y?Q?a?= ", "=?x?B?", "((\\", "\"\\", "<a@b>,", "a:b;", "<@a:", "a*0*=x;", ";a=\"", "''%", "<a@b><", ">", "\t", "../",
    ])
    func largeValues(unit: String) throws {
        var findings = Findings()
        let half = String(repeating: unit, count: (32 << 10) / unit.utf8.count)
        for value in [half + half, half + String(repeating: " ", count: 32 << 10), "a/b;" + half] {
            findings.checkEncodedWords(Array(value.utf8))
            findings.checkAddresses(Array(value.utf8))
            for name in ["Content-Type", "Content-Disposition", "Message-ID: <a@b>\r\nReferences"] {
                findings.readHeader(Array("\(name): ".utf8) + Self.folded(value) + Array("\r\n\r\n".utf8), limits: HeaderLimits())
            }
        }
        #expect(findings.problems == [])
    }

    /// Folds a value every 900 bytes, to keep within the line limit.
    private static func folded(_ value: String) -> [UInt8] {
        let bytes = Array(value.utf8)
        return stride(from: 0, to: bytes.count, by: 900).flatMap { Array("\r\n ".utf8) + bytes[$0..<min($0 + 900, bytes.count)] }
    }
}
