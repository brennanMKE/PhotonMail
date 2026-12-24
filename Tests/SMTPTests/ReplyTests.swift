import HTTPCore
import MailTestSupport
import SMTP
import Testing

@Suite struct ReplyTests {
    /// Every reply in `pieces`, as code, status and lines.
    static func read(_ pieces: [ArraySlice<UInt8>], limits: ReplyLimits = ReplyLimits()) throws(ReplyError) -> [String] {
        var reader = ReplyReader(limits: limits)
        var found: [String] = []
        for piece in pieces {
            var rest = piece
            repeat {
                let taken = ByteBuffer(bytes: rest).withReadableSpan { reader.append($0) }
                rest = rest.dropFirst(taken)
                while let reply = try reader.next() {
                    let lines = reply.lines.map { $0.string(in: reply.bytes) }
                    found.append("\(reply.code) \(reply.status?.description ?? "-") \(lines)")
                }
            } while !rest.isEmpty
        }
        return found
    }

    static func read(_ text: String) throws(ReplyError) -> [String] { try read([Array(text.utf8)[...]]) }

    @Test func readsReplies() {
        let input = "220 hi\r\n250-a.example.com\r\n250-SIZE 100\r\n250\r\n550 5.1.1 no one\r\n550-5.7.1\r\n550 5.7.1 x\r\n250 \r\n"
        let mismatch = SplitCheck.mismatch(in: Array(input.utf8), reference: { _ throws(ReplyError) in
            [#"220 - ["hi"]"#, #"250 - ["a.example.com", "SIZE 100", ""]"#, #"550 5.1.1 ["5.1.1 no one"]"#,
             #"550 5.7.1 ["5.7.1", "5.7.1 x"]"#, #"250 - [""]"#]
        }, parse: { pieces throws(ReplyError) in try Self.read(pieces) })
        #expect(mismatch == nil)
    }

    @Test(arguments: ["550 4.1.1 other class", "250 2.1 short", "250 2.1.1.1", "250 2.1.1x", "250 2..1", "250 2.1234.1", "354 3.0.0", "250 .1.1"])
    func ignoresOddStatusCodes(_ line: String) throws {
        let replies = try Self.read(line + "\r\n")
        // `3` is no class in RFC 3463, but it agrees with the code and does no harm.
        #expect(replies.first?.dropFirst(4).hasPrefix(line.hasPrefix("354") ? "3.0.0" : "-") == true)
    }

    @Test(arguments: [
        "hello", "", "25", "25x ok", "2500 ok", "250_ok", "150 ok", "650 ok", "260 ok", " 250 ok", "250-a\r\n251 b", "250-a\r\n550 b", "250-a\r\nb",
        "250 a\rb", "250 a\nb", "250 a\0b", "250-a\n250 b",
    ])
    func refusesWhatIsNoReply(_ text: String) {
        #expect(throws: ReplyError.malformed) { try Self.read(text + "\r\n") }
    }

    @Test func limitsHold() {
        var limits = ReplyLimits()
        (limits.lineLength, limits.lines) = (10, 3)
        let input = { (text: String) in [Array(text.utf8)[...]] }
        #expect(throws: ReplyError.reader(.lineTooLong(limit: 10))) { try Self.read(input("250 1234567\r\n"), limits: limits) }
        #expect(throws: ReplyError.tooManyLines(limit: 3)) { try Self.read(input("250-\r\n250-\r\n250-\r\n250 \r\n"), limits: limits) }
        #expect(throws: Never.self) { try Self.read(input("250-\r\n250-\r\n250 123456\r\n"), limits: limits) }
    }

    @Test func repeatsItsError() {
        var reader = ReplyReader()
        _ = ByteBuffer("x\r\n250 ok\r\n").withReadableSpan { reader.append($0) }
        for _ in 0..<2 {
            do throws(ReplyError) {
                _ = try reader.next()
                Issue.record("no error")
            } catch { #expect(error == .malformed) }
        }
    }
}
