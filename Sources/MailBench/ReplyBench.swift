import AgentInterface
import HTTPCore

/// Writing the largest replies as JSON. No other work gets the thread within a piece.
enum ReplyBench {
    static func run() async throws {
        print("\n### Writing large replies as JSON\n")
        printMeasureHeader()
        let plain = String(repeating: "An ordinary line of mail.\r\n", count: 256 * 1024 / 27)
        let hidden = String(repeating: "\u{202E}", count: 256 * 1024 / 3)
        let file = ByteBuffer(bytes: [UInt8](repeating: 0x5A, count: 1_000_000))
        let values: [(String, JSONOutput, Int)] = [
            ("256 KB of text", .string(plain), plain.utf8.count), ("256 KB of hidden characters", .string(hidden), hidden.utf8.count),
            ("256 KB of text, in the text of an MCP result", .encoded(.string(plain)), plain.utf8.count), ("1 MB file as base64", .base64(file), 1_000_000),
        ]
        for (name, value, size) in values {
            await measure("\(name), whole", bytes: size) {
                var pieces = JSONPieces(value)
                while let piece = pieces.next() { blackHole(piece) }
            }
            await measure("\(name), first piece") {
                var pieces = JSONPieces(value)
                blackHole(pieces.next())
            }
        }
    }
}
