import HTTPCore
import MailCore
import MailTestSupport
import Testing

@Suite struct TransferDecoderTests {
    struct Decoded: Equatable {
        var text: String
        var isDamaged: Bool
    }
    enum Never: Error, Equatable {}

    static func decode(_ pieces: [ArraySlice<UInt8>], _ encoding: TransferDecoder.Encoding) -> Decoded {
        var decoder = TransferDecoder(encoding)
        var output = ByteBuffer()
        for piece in pieces {
            let before = output.readableBytes
            ByteBuffer(bytes: piece).withReadableSpan { decoder.decode($0, into: &output) }
            #expect(output.readableBytes - before <= TransferDecoder.maximumOutput(for: piece.count))
        }
        decoder.finish(into: &output)
        return Decoded(text: output.readableView.string(in: output), isDamaged: decoder.isDamaged)
    }

    /// Decodes `input` with every cut, which must all agree, and returns the result.
    static func decodeEveryWay(_ input: String, _ encoding: TransferDecoder.Encoding) -> Decoded {
        let bytes = Array(input.utf8)
        let mismatch = SplitCheck.mismatch(in: bytes) { (pieces) throws(Never) -> Decoded in decode(pieces, encoding) }
        #expect(mismatch == nil)
        return decode([bytes[...]], encoding)
    }

    @Test(arguments: [
        ("", "", false), ("Zg==", "f", false), ("Zm8=", "fo", false), ("Zm9v", "foo", false),
        ("Zm9vYg==", "foob", false), ("Zm9vYmE=", "fooba", false), ("Zm9vYmFy", "foobar", false),
        ("Zm9v\r\nYmFy\r\n", "foobar", false), (" Z m9v\t", "foo", false),
        ("Zm9v!YmFy", "foobar", true),
        ("Zm8", "fo", true), ("Zg", "f", true), ("Zm9vY", "foo", true),
        ("Zg==Zm9v", "f", true), ("Zg==\r\n", "f", false),
        ("=", "", true), ("Z=", "", true),
    ])
    func base64(input: String, text: String, isDamaged: Bool) {
        #expect(Self.decodeEveryWay(input, .base64) == Decoded(text: text, isDamaged: isDamaged))
    }

    @Test(arguments: [
        ("", "", false), ("plain", "plain", false),
        ("caf=C3=A9", "caf\u{E9}", false), ("caf=c3=a9", "caf\u{E9}", false),
        ("a=3Db", "a=b", false),
        ("one=\r\ntwo", "onetwo", false), ("one= \t\r\ntwo", "onetwo", false),
        ("one  \r\ntwo", "one\r\ntwo", false), ("one \t", "one", false), ("a  b", "a  b", false),
        ("a =3D", "a =", false),
        ("a=", "a", true), ("a=4", "a=4", true), ("a=\r", "a", true),
        ("a=zz", "a=zz", true), ("a=4z", "a=4z", true), ("50% = x", "50% = x", true), ("a= =41", "a= A", true),
        ("a==41", "a=A", true), ("a=\rb", "a=\rb", true),
        ("a\nb", "a\nb", true), ("a \rb", "a \rb", true), ("a=\nb", "ab", true), ("a\r", "a\r", true),
        ("caf\u{E9}", "caf\u{E9}", true),
    ])
    func quotedPrintable(input: String, text: String, isDamaged: Bool) {
        #expect(Self.decodeEveryWay(input, .quotedPrintable) == Decoded(text: text, isDamaged: isDamaged))
    }

    /// Endless white space is passed on instead of being held.
    @Test func whiteSpaceHeldBackIsBounded() {
        let spaces = String(repeating: " ", count: 10_000)
        #expect(Self.decode([Array((spaces + "x").utf8)[...]], .quotedPrintable).text == spaces + "x")
        #expect(Self.decode([Array(("=" + spaces + "x").utf8)[...]], .quotedPrintable).text == "=" + spaces + "x")
        #expect(Self.decode([Array((spaces + "\r\n").utf8)[...]], .quotedPrintable).text.utf8.count <= 10_000 + 2)
    }

    @Test func identityPassesBytesThrough() {
        #expect(Self.decodeEveryWay("a=3D \r\n\0", .identity) == Decoded(text: "a=3D \r\n\0", isDamaged: false))
    }

    /// 16 MiB through one small output buffer.
    @Test(.timeLimit(.minutes(1)), arguments: [
        (TransferDecoder.Encoding.base64, "QUJDREVGR0hJSktM", 12), (.quotedPrintable, "=41BCDEFGHIJKL =\r\n", 13),
    ])
    func longBodyUsesConstantMemory(encoding: TransferDecoder.Encoding, unit: String, decodedCount: Int) {
        let piece = ByteBuffer(bytes: Array(String(repeating: unit, count: 256).utf8))
        let rounds = (16 << 20) / piece.readableBytes
        var decoder = TransferDecoder(encoding)
        var output = ByteBuffer(capacity: TransferDecoder.maximumOutput(for: piece.readableBytes))
        let capacity = output.capacity
        var total = 0
        for _ in 0..<rounds {
            piece.withReadableSpan { decoder.decode($0, into: &output) }
            total += output.readableBytes
            output.clear()
        }
        decoder.finish(into: &output)
        #expect(total + output.readableBytes == rounds * 256 * decodedCount)
        #expect(output.capacity == capacity)
        #expect(!decoder.isDamaged)
    }
}
