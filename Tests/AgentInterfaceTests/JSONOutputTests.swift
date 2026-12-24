import Foundation
import HTTPCore
import Testing
@testable import AgentInterface

private func text(_ value: JSONOutput) -> String {
    let bytes = value.bytes
    return bytes.readableView.string(in: bytes)
}

private func parsed(_ text: String) throws -> Any {
    try JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed)
}

@Suite(.timeLimit(.minutes(1))) struct JSONOutputTests {
    @Test func everyKindOfValue() {
        let value: JSONOutput = [
            "text": "a", "number": .integer(.min), "yes": .boolean(true), "no": .boolean(false), "nothing": .null, "list": [.integer(1), "b", []],
            "empty": [:], "bytes": .base64(ByteBuffer("hello")),
        ]
        #expect(text(value) == #"{"text":"a","number":-9223372036854775808,"yes":true,"no":false,"nothing":null,"list":[1,"b",[]],"empty":{},"bytes":"aGVsbG8="}"#)
    }

    @Test func everyCharacterComesBack() throws {
        var all = ""
        for value in 0...0x10FFFF as ClosedRange<UInt32> where value < 0x3000 || value % 97 == 0 {
            if let scalar = Unicode.Scalar(value) { all.unicodeScalars.append(scalar) }
        }
        let written = text(["a": .string(all)])
        let back = try #require(try parsed(written) as? [String: String])
        #expect(back["a"].map { Array($0.unicodeScalars) } == Array(all.unicodeScalars))
    }

    /// Nothing that ends a line or an event, and nothing that a person can't see.
    @Test func nothingHiddenIsWrittenAsItIs() {
        let hidden = "\0\u{1}\n\r\t\u{7F}\u{85}\u{9B}\u{AD}\u{200B}\u{200E}\u{202E}\u{2028}\u{2029}\u{2066}\u{FEFF}\u{E0041}"
        let written = text(.string("\"\\" + hidden + "é🙂"))
        #expect(written == #""\"\\\u0000\u0001\n\r\t\u007f\u0085\u009b\u00ad\u200b\u200e\u202e\u2028\u2029\u2066\ufeff\udb40\udc41é🙂""#)
    }

    @Test func aTextInsideATextComesBack() throws {
        let inner: JSONOutput = ["a": .string("\"\\\n\u{202E}</script>"), "b": [.encoded("x\"")]]
        let outer = try #require(try parsed(text(["t": .encoded(inner)])) as? [String: String])
        #expect(outer["t"] == text(inner))
    }

    @Test func longValuesComeInPieces() throws {
        let long = String(repeating: "é\"\u{202E}x", count: 40_000)
        let bytes = [UInt8]((0..<100_001).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        let value: JSONOutput = ["text": .string(long), "file": .base64(ByteBuffer(bytes: bytes)), "inner": .encoded(["text": .string(long)]), "end": .null]
        var pieces = JSONPieces(value)
        var whole = ByteBuffer()
        var count = 0
        while let piece = pieces.next() {
            #expect(piece.readableBytes > 0 && piece.readableBytes <= JSONPieces.pieceSize * 13)
            whole.append(piece)
            count += 1
        }
        #expect(count > 10)
        let back = try #require(try parsed(whole.readableView.string(in: whole)) as? [String: Any])
        #expect(back["text"] as? String == long)
        #expect((back["file"] as? String).flatMap { Data(base64Encoded: $0) } == Data(bytes))
        #expect(try (parsed(try #require(back["inner"] as? String)) as? [String: String])?["text"] == long)
    }

    @Test func base64OfEveryLength() {
        for length in 0...50 {
            let bytes = (0..<length).map { UInt8(200 - $0) }
            #expect(text(.base64(ByteBuffer(bytes: bytes))) == "\"\(Data(bytes).base64EncodedString())\"")
        }
        // At the end of a piece.
        for length in JSONPieces.pieceSize / 4 * 3 - 2...JSONPieces.pieceSize / 4 * 3 + 2 {
            let bytes = [UInt8](repeating: 0xA5, count: length)
            #expect(text(.base64(ByteBuffer(bytes: bytes))) == "\"\(Data(bytes).base64EncodedString())\"")
        }
    }
}
