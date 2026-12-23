import HTTPCore
import MailCore
import MailTestSupport
import Testing

@Suite struct HeaderParserTests {
    enum Failure: Error, Equatable { case header(HeaderError), reader(WireReaderError) }

    /// Reads a header from pieces and returns it with whether an empty line ended it.
    static func parse(_ pieces: [ArraySlice<UInt8>], limits: HeaderLimits = HeaderLimits()) throws(Failure) -> (HeaderBlock, Bool) {
        var reader = WireReader(limits: .init(lineLength: 998, blockSize: 0))
        var parser = HeaderParser(limits: limits)
        do {
            for piece in pieces {
                var rest = piece
                while !rest.isEmpty {
                    rest = rest.dropFirst(ByteBuffer(bytes: rest).withReadableSpan { reader.append($0) })
                    while let line = try reader.nextLine() {
                        if try parser.add(line, from: reader.buffer) { return (parser.header, true) }
                    }
                }
            }
        } catch let error as HeaderError { throw .header(error) } catch { throw .reader(error as! WireReaderError) }
        return (parser.header, false)
    }

    static func parse(_ text: String, limits: HeaderLimits = HeaderLimits()) throws(Failure) -> HeaderBlock {
        try parse([Array(text.utf8)[...]], limits: limits).0
    }

    /// Fields as `name=value`, malformed lines as `!line`.
    static func summary(_ header: HeaderBlock) -> [String] {
        header.fields.map { $0.isMalformed ? "!" + header.value(of: $0) : $0.name.string(in: header.bytes) + "=" + header.value(of: $0) }
    }

    @Test func keepsOrderAndDuplicates() throws {
        let header = try Self.parse("Received: one\r\nSubject: Hi\r\nReceived:two\r\n\r\nBody: no\r\n")
        #expect(Self.summary(header) == ["Received=one", "Subject=Hi", "Received=two"])
        #expect(header.fields(named: "RECEIVED").map(header.value(of:)) == ["one", "two"])
        #expect(header.first(named: "subject").map(header.value(of:)) == "Hi")
        #expect(header.first(named: "Subjec") == nil)
    }

    @Test func endsWithOrWithoutABody() throws {
        #expect(try Self.parse([Array("A: 1\r\n\r\n".utf8)[...]]).1)
        #expect(try !Self.parse([Array("A: 1\r\n".utf8)[...]]).1)
        #expect(try Self.parse("\r\nA: 1\r\n").fields.isEmpty)
    }

    @Test(arguments: [
        ("S: a\r\n b\r\n", "a b"),
        ("S: a\r\n\t  b\r\n", "a\t  b"),
        ("S:\r\n a\r\n", "a"),
        ("S: a \r\n \r\n", "a"),
        ("S: a\r\n \r\n b\r\n", "a  b"),
        ("S:\r\n", ""),
        ("S:   \r\n", ""),
        ("S: a:b\r\n", "a:b"),
    ])
    func unfolds(input: String, value: String) throws {
        let header = try Self.parse(input)
        #expect(header.fields.count == 1)
        #expect(header.value(of: header.fields[0]) == value)
    }

    @Test func rawValueKeepsTheFold() throws {
        let header = try Self.parse("S: a\r\n b\r\nT: c\r\n")
        #expect(header.fields[0].rawValue.string(in: header.bytes) == " a\r\n b")
        #expect(header.fields[0].lineCount == 2)
        #expect(header.fields[1].lineCount == 1)
    }

    @Test(arguments: ["no colon", ": no name", "na me: x", "n\u{E9}: x", " leading continuation"])
    func malformedLinesDoNotLoseTheirNeighbours(line: String) throws {
        let header = try Self.parse(line == " leading continuation" ? "\(line)\r\nB: 2\r\n" : "A: 1\r\n\(line)\r\nB: 2\r\n")
        let good = header.fields.filter { !$0.isMalformed }.map(header.value(of:))
        #expect(good == (line == " leading continuation" ? ["2"] : ["1", "2"]))
        #expect(header.fields.count == good.count + 1)
    }

    /// A continuation belongs to the malformed line before it, never to an earlier field.
    @Test func continuationOfAMalformedLineStaysWithIt() throws {
        let header = try Self.parse("To: a\r\nbroken\r\n more\r\n")
        #expect(Self.summary(header) == ["To=a", "!broken more"])
    }

    @Test func spaceBeforeTheColonIsReported() throws {
        let header = try Self.parse("From : a\r\nTo: b\r\n")
        #expect(Self.summary(header) == ["From=a", "To=b"])
        #expect(header.fields.map(\.hasSpaceBeforeColon) == [true, false])
    }

    @Test func unusualBytesAreReportedPerField() throws {
        let header = try Self.parse("A: x\r\nB: \0\r\nC: x\r\n y\rz\r\nD: a\nb\r\nE: \u{E9}\r\n")
        #expect(header.fields.map(\.hasNUL) == [false, true, false, false, false])
        #expect(header.fields.map(\.hasBareCR) == [false, false, true, false, false])
        #expect(header.fields.map(\.hasBareLF) == [false, false, false, true, false])
        #expect(header.value(of: header.fields[4]) == "\u{E9}")
    }

    @Test func limitsAreExact() throws {
        let input = "A: 1\r\nB: 2\r\n 3\r\n"
        #expect(try Self.parse(input, limits: .init(bytes: input.utf8.count, fields: 2, linesPerField: 2)).fields.count == 2)
        #expect(throws: Failure.header(.tooManyBytes(limit: input.utf8.count - 1))) {
            try Self.parse(input, limits: .init(bytes: input.utf8.count - 1))
        }
        #expect(throws: Failure.header(.tooManyFields(limit: 1))) { try Self.parse(input, limits: .init(fields: 1)) }
        #expect(throws: Failure.header(.tooManyLinesInField(limit: 1))) { try Self.parse(input, limits: .init(linesPerField: 1)) }
        #expect(throws: Failure.header(.tooManyFields(limit: 1))) { try Self.parse("bad\r\nworse\r\n", limits: .init(fields: 1)) }
    }

    @Test(arguments: [
        "Subject: a\r\n folded\r\nbad line\r\nFrom : x\r\n\r\nbody", "A: \0\rx\ny\r\n", "\r\n", "A: 1", "x\r\n y\r\n z\r\nB: 2\r\n",
        "A: 1\r\nB: 2\r\nC: 3\r\nD: 4\r\nE: 5\r\nF: 6\r\n",
    ])
    func survivesEveryCut(input: String) {
        let result = SplitCheck.mismatch(in: Array(input.utf8)) { (pieces) throws(Failure) -> [String] in
            let (header, ended) = try Self.parse(pieces, limits: .init(fields: 5))
            return Self.summary(header) + ["\(ended)"]
        }
        #expect(result == nil)
    }
}
