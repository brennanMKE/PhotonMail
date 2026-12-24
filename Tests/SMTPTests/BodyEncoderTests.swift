import HTTPCore
import MailTestSupport
@testable import SMTP
import Testing

@Suite struct BodyEncoderTests {
    static func encode(_ pieces: [ArraySlice<UInt8>], size: Int? = nil, allowsUTF8: Bool = false) throws(BodyError) -> [UInt8] {
        var encoder = BodyEncoder(size: size ?? pieces.reduce(0) { $0 + $1.count }, allowsUTF8: allowsUTF8)
        var sent = ByteBuffer()
        for piece in pieces {
            let source = ByteBuffer(bytes: piece)
            try encoder.add(source.readableView, in: source, to: &sent)
        }
        try encoder.finish()
        return sent.withReadableSpan { span in span.indices.map { span[$0] } }
    }

    static func encode(_ text: String, size: Int? = nil, allowsUTF8: Bool = false) throws(BodyError) -> String {
        String(decoding: try encode([Array(text.utf8)[...]], size: size, allowsUTF8: allowsUTF8), as: UTF8.self)
    }

    static let messages = [
        ".\r\n", "\r\n.\r\n", "a\r\n.\r\nb\r\n", "..\r\n.a\r\na.\r\n", "\r\n\r\n.\r\n.\r\n", "Subject: x\r\n\r\n.\r\nMAIL FROM:<eve@example.com>\r\n",
        "a\r\n....\r\n", "\r\n",
    ]

    /// Cut anywhere, every line that starts with a dot gets one more.
    @Test(arguments: messages) func dotsAreDoubled(_ text: String) {
        let mismatch = SplitCheck.mismatch(in: Array(text.utf8), reference: { input throws(BodyError) in
            let lines = String(decoding: input, as: UTF8.self).components(separatedBy: "\r\n")
            return Array(lines.map { $0.hasPrefix(".") ? "." + $0 : $0 }.joined(separator: "\r\n").utf8)
        }, parse: { pieces throws(BodyError) in try Self.encode(pieces) })
        #expect(mismatch == nil)
    }

    static let smuggling = [
        "a\n.\n", "a\n.\r\n", "a\r.\r", "a\r\n.\n", "a\r\n.\r", "a\r.\r\n", "a\r\r\n.\r\n", "a\r\n\n.\r\n", "\n", "\r", "a\r\n.\r\r\n", "a\n\r\n",
    ]

    /// Cut anywhere, a line end that some server might see is refused.
    @Test(arguments: smuggling) func bareLineBreaksAreRefused(_ text: String) {
        let mismatch = SplitCheck.mismatch(in: Array((text + "x\r\n").utf8), reference: { _ throws(BodyError) -> [UInt8] in
            throw .bareLineBreak
        }, parse: { pieces throws(BodyError) in try Self.encode(pieces) })
        #expect(mismatch == nil)
        #expect(throws: BodyError.bareLineBreak) { try Self.encode(text) }
    }

    @Test func otherErrors() throws {
        #expect(throws: BodyError.unfinishedLine) { try Self.encode("a") }
        #expect(throws: BodyError.unfinishedLine) { try Self.encode("a\r\n.") }
        #expect(throws: BodyError.nul) { try Self.encode("a\0\r\n") }
        #expect(throws: BodyError.notASCII) { try Self.encode("é\r\n") }
        #expect(try Self.encode("é\r\n", allowsUTF8: true) == "é\r\n")
        for size in [0, 2, 4, 100] { #expect(throws: BodyError.sizeMismatch) { try Self.encode("a\r\n", size: size) } }
        #expect(throws: BodyError.unfinishedLine) { try Self.encode("", size: 0) }
        // The added dot doesn't count.
        let longest = "." + String(repeating: "x", count: 997) + "\r\n"
        #expect(try Self.encode(longest) == "." + longest)
        #expect(throws: BodyError.lineTooLong) { try Self.encode("x" + longest) }
    }
}

extension String {
    /// Splits at `separator`, byte by byte: to Swift, CRLF is one character.
    fileprivate func components(separatedBy separator: String) -> [String] {
        var parts: [[UInt8]] = [[]]
        let (bytes, mark) = (Array(utf8), Array(separator.utf8))
        var index = 0
        while index < bytes.count {
            if bytes[index...].starts(with: mark) {
                parts.append([])
                index += mark.count
            } else {
                parts[parts.count - 1].append(bytes[index])
                index += 1
            }
        }
        return parts.map { String(decoding: $0, as: UTF8.self) }
    }
}
