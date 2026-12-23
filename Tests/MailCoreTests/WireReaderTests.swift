import HTTPCore
import HTTPTestSupport
import MailCore
import Testing

@Suite struct WireReaderTests {
    static func reader(line: Int = 16, block: Int = 1 << 30) -> WireReader {
        WireReader(limits: .init(lineLength: line, blockSize: block))
    }

    /// Appends all of `text`, which must fit.
    static func feed(_ text: String, to reader: inout WireReader) {
        let taken = push(Array(text.utf8)[...], to: &reader)
        #expect(taken == text.utf8.count)
    }

    /// Appends what fits of `bytes` and returns how many were taken.
    static func push(_ bytes: ArraySlice<UInt8>, to reader: inout WireReader) -> Int {
        ByteBuffer(bytes: bytes).withReadableSpan { reader.append($0) }
    }

    static func text(_ view: ByteView, in reader: WireReader) -> String { view.string(in: reader.buffer) }

    @Test func emptyInputNeedsMore() throws {
        var reader = Self.reader()
        #expect(try reader.nextLine() == nil)
        #expect(reader.nextBlockPiece() == nil)
    }

    @Test func returnsEachLineWithoutItsEnding() throws {
        var reader = Self.reader()
        Self.feed("one\r\n\r\ntwo\r\nrest", to: &reader)
        var lines: [String] = []
        while let line = try reader.nextLine() { lines.append(Self.text(line.bytes, in: reader)) }
        #expect(lines == ["one", "", "two"])
    }

    @Test func endingMaySplitAcrossReads() throws {
        var reader = Self.reader()
        Self.feed("one\r", to: &reader)
        #expect(try reader.nextLine() == nil)
        Self.feed("\ntwo", to: &reader)
        let first = try reader.nextLine()
        let line = try #require(first)
        #expect(Self.text(line.bytes, in: reader) == "one")
        #expect(!line.hasBareCR)
        #expect(try reader.nextLine() == nil)
    }

    @Test(arguments: [false, true])
    func lineAtTheLimitIsAccepted(bytewise: Bool) throws {
        var reader = Self.reader(line: 8)
        var found: String?
        for piece in bytewise ? "12345678\r\n".map(String.init(_:)).flatMap({ $0 == "\r\n" ? ["\r", "\n"] : [$0] }) : ["12345678\r\n"] {
            #expect(found == nil)
            Self.feed(piece, to: &reader)
            if let line = try reader.nextLine() { found = Self.text(line.bytes, in: reader) }
        }
        #expect(found == "12345678")
    }

    @Test(arguments: ["123456789", "123456789\r\n", "12345678\rx", "12345678\n"])
    func lineOverTheLimitFailsForGood(input: String) {
        var reader = Self.reader(line: 8)
        Self.feed(input, to: &reader)
        #expect(throws: WireReaderError.lineTooLong(limit: 8)) { try reader.nextLine() }
        #expect(throws: WireReaderError.lineTooLong(limit: 8)) { try reader.nextLine() }
    }

    @Test func returnedBytesAreNotLimitedByWhatFollows() throws {
        var reader = Self.reader(line: 4)
        Self.feed("ab\r\n123456", to: &reader)
        #expect(try reader.nextLine() != nil)
        #expect(throws: WireReaderError.lineTooLong(limit: 4)) { try reader.nextLine() }
    }

    @Test(arguments: [
        ("plain\r\n", false, false, false),
        ("a\rb\r\n", true, false, false),
        ("a\r\r\n", true, false, false),
        ("a\nb\r\n", false, true, false),
        ("\n\r\n", false, true, false),
        ("a\0b\r\n", false, false, true),
    ])
    func unusualBytesAreReported(input: String, cr: Bool, lf: Bool, nul: Bool) throws {
        // Whole, then one byte at a time.
        for size in [input.utf8.count, 1] {
            var reader = Self.reader()
            var line: WireReader.Line?
            let bytes = Array(input.utf8)
            for start in stride(from: 0, to: bytes.count, by: size) {
                #expect(line == nil)
                let taken = Self.push(bytes[start..<(start + size)], to: &reader)
                #expect(taken == size)
                line = try reader.nextLine()
            }
            let found = try #require(line)
            #expect(found.hasBareCR == cr)
            #expect(found.hasBareLF == lf)
            #expect(found.hasNUL == nul)
            #expect(found.bytes.length == bytes.count - 2)
        }
    }

    @Test func reportsDoNotCarryOverToTheNextLine() throws {
        var reader = Self.reader()
        Self.feed("a\0\n\rb\r\nok\r\n", to: &reader)
        _ = try reader.nextLine()
        let following = try reader.nextLine()
        let next = try #require(following)
        #expect(!next.hasBareCR && !next.hasBareLF && !next.hasNUL)
    }

    @Test func eachByteIsSearchedOnce() throws {
        let length = 10_000
        var reader = Self.reader(line: length)
        for _ in 0..<length {
            Self.feed("x", to: &reader)
            #expect(try reader.nextLine() == nil)
        }
        Self.feed("\r\n", to: &reader)
        #expect(try reader.nextLine()?.bytes.length == length)
        #expect(reader.bytesExamined == length + 2)
    }

    @Test func blockSizeIsCheckedFirst() throws {
        var reader = Self.reader(block: 100)
        #expect(throws: WireReaderError.blockSizeRefused(size: 101, limit: 100)) { try reader.beginBlock(size: 101) }
        #expect(throws: WireReaderError.blockSizeRefused(size: -1, limit: 100)) { try reader.beginBlock(size: -1) }
        #expect(reader.blockRemaining == 0)
        try reader.beginBlock(size: 100)
        #expect(reader.blockRemaining == 100)
    }

    @Test func blockIsExactAndLinesResumeAfterIt() throws {
        var reader = Self.reader()
        Self.feed("{5}\r\na\r\nbc)\r\n", to: &reader)
        let announced = try reader.nextLine()
        #expect(announced.map { Self.text($0.bytes, in: reader) } == "{5}")
        try reader.beginBlock(size: 5)
        #expect(throws: WireReaderError.blockUnfinished(remaining: 5)) { try reader.nextLine() }
        #expect(throws: WireReaderError.blockUnfinished(remaining: 5)) { try reader.beginBlock(size: 1) }
        let first = reader.nextBlockPiece()
        let piece = try #require(first)
        #expect(Self.text(piece, in: reader) == "a\r\nbc")
        #expect(reader.nextBlockPiece() == nil)
        let last = try reader.nextLine()
        #expect(last.map { Self.text($0.bytes, in: reader) } == ")")
    }

    @Test func emptyBlockEndsAtOnce() throws {
        var reader = Self.reader()
        Self.feed("x\r\n", to: &reader)
        try reader.beginBlock(size: 0)
        #expect(reader.nextBlockPiece() == nil)
        #expect(try reader.nextLine() != nil)
    }

    /// Lines around a 4 MiB block, through a transport, in one fixed buffer of a few hundred bytes.
    @Test(.timeLimit(.minutes(1)), arguments: [1 << 20, 61])
    func largeBlockStaysInAFixedBuffer(receiveSize: Int) async throws {
        let size = 4 << 20
        let (client, server) = InMemoryTransport.makePair(
            client: .init(receiveChunking: .fixed(receiveSize)), server: .init(capturesSentBytes: false))
        async let sending: Void = {
            try await server.send(ByteBuffer("start\r\n"), endOfStream: false)
            let chunk = ByteBuffer(bytes: (0..<(1 << 16)).map { UInt8(truncatingIfNeeded: $0) })
            for _ in 0..<(size / chunk.readableBytes) { try await server.send(chunk, endOfStream: false) }
            try await server.send(ByteBuffer("end\r\n"), endOfStream: true)
        }()

        var reader = Self.reader(line: 100)
        var lines: [String] = []
        var received = 0
        var sum = 0
        reading: while true {
            #expect(reader.buffer.capacity == reader.capacity)
            if let piece = reader.nextBlockPiece() {
                received += piece.length
                sum += reader.buffer.withSpan(of: piece) { bytes in
                    var total = 0
                    for index in bytes.indices { total += Int(bytes[index]) }
                    return total
                }
                continue
            }
            if reader.blockRemaining == 0, let line = try reader.nextLine() {
                lines.append(Self.text(line.bytes, in: reader))
                if lines.count == 1 { try reader.beginBlock(size: size) }
                continue
            }
            let count = try await reader.fill { buffer, maxLength in
                try await client.receive(into: &buffer, maxLength: maxLength)
            }
            if count == 0 { break reading }
        }
        try await sending
        #expect(lines == ["start", "end"])
        #expect(received == size)
        #expect(sum == size / 256 * (255 * 128))
        #expect(reader.capacity == 204)
    }

    /// Many lines of every length, received in every small size, never run out of room.
    @Test func roomNeverRunsOut() throws {
        let limit = 9
        let input = (0..<200).map { String(repeating: "x", count: $0 % (limit + 1)) + "\r\n" }.joined()
        let bytes = Array(input.utf8)
        for step in 1...30 {
            var reader = Self.reader(line: limit)
            var offset = 0
            var lengths: [Int] = []
            while true {
                while let line = try reader.nextLine() { lengths.append(line.bytes.length) }
                if offset == bytes.count { break }
                let taken = Self.push(bytes[offset..<min(offset + step, bytes.count)], to: &reader)
                try #require(taken > 0)
                offset += taken
            }
            #expect(lengths == (0..<200).map { $0 % (limit + 1) })
            #expect(reader.buffer.capacity == reader.capacity)
        }
    }
}
