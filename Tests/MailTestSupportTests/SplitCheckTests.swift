import HTTPCore
import MailCore
import MailTestSupport
import Testing

@Suite struct SplitCheckTests {
    enum LineError: Error, Equatable { case tooLong }

    /// Finds CRLF only inside one piece, so it loses an ending cut in two.
    static func brokenLines(_ pieces: [ArraySlice<UInt8>]) throws(LineError) -> [String] {
        var lines: [String] = []
        var current: [UInt8] = []
        for piece in pieces {
            var index = piece.startIndex
            while index < piece.endIndex {
                if piece[index] == 0x0D, index + 1 < piece.endIndex, piece[index + 1] == 0x0A {
                    lines.append(String(decoding: current, as: UTF8.self))
                    current = []
                    index += 2
                } else {
                    current.append(piece[index])
                    index += 1
                }
            }
        }
        return lines
    }

    /// Splits lines with the project's reader.
    static func readerLines(_ pieces: [ArraySlice<UInt8>]) throws(WireReaderError) -> [String] {
        var reader = WireReader(limits: .init(lineLength: 12, blockSize: 0))
        var lines: [String] = []
        for piece in pieces {
            var rest = piece
            while !rest.isEmpty {
                rest = rest.dropFirst(ByteBuffer(bytes: rest).withReadableSpan { reader.append($0) })
                while let line = try reader.nextLine() { lines.append(line.bytes.string(in: reader.buffer)) }
            }
        }
        return lines
    }

    /// A simple, slow parser to compare with.
    static func referenceLines(_ input: [UInt8]) throws(WireReaderError) -> [String] {
        var lines: [String] = []
        var current: [UInt8] = []
        for byte in input {
            current.append(byte)
            if current.suffix(2) == [0x0D, 0x0A] {
                lines.append(String(decoding: current.dropLast(2), as: UTF8.self))
                current = []
            } else if current.count - (byte == 0x0D ? 1 : 0) > 12 {
                throw .lineTooLong(limit: 12)
            }
        }
        return lines
    }

    @Test func catchesALostLineEnding() throws {
        let result = SplitCheck.mismatch(in: Array("ab\r\ncd\r\n".utf8), parse: Self.brokenLines)
        let found = try #require(result)
        #expect(found.cut == .at(3))
        #expect(found.expected == .success(["ab", "cd"]))
        #expect(found.context == "ab\\r|\\ncd\\r\\n")
        #expect(found.description.contains("cut at offset 3"))
    }

    @Test func comparesErrors() throws {
        // Fails only when it sees more than three bytes at once.
        func parse(_ pieces: [ArraySlice<UInt8>]) throws(LineError) -> Int {
            for piece in pieces where piece.count > 3 { throw .tooLong }
            return 0
        }
        let result = SplitCheck.mismatch(in: Array("abcde".utf8), parse: parse)
        let found = try #require(result)
        #expect(found.expected == .failure(.tooLong))
        #expect(found.actual == .success(0))
        #expect(found.cut == .at(2))
    }

    @Test func comparesWithAReference() throws {
        func parse(_ pieces: [ArraySlice<UInt8>]) throws(LineError) -> Int { 1 }
        func reference(_ input: [UInt8]) throws(LineError) -> Int { 2 }
        let result = SplitCheck.mismatch(in: Array("a".utf8), reference: reference, parse: parse)
        let found = try #require(result)
        #expect(found.cut == .whole)
    }

    @Test(arguments: [
        "", "\r\n", "one\r\ntwo\r\n", "a\rb\nc\r\r\n", "exactly12byt\r\nx", "thirteen byte", "thirteen byte\r\n", "ok\r\n0123456789abcdef",
    ])
    func wireReaderSurvivesEveryCut(input: String) {
        let result = SplitCheck.mismatch(in: Array(input.utf8), reference: Self.referenceLines, parse: Self.readerLines)
        #expect(result == nil)
    }
}
