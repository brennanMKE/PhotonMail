import HTTPCore
import MailCore

/// Reading and parsing mail, from memory.
enum ParseBench {
    static func run() async throws {
        print("\n### Reading and parsing\n")
        printMeasureHeader()

        let line = String(repeating: "x", count: 76) + "\r\n"
        let lines = ByteBuffer(bytes: Array(String(repeating: line, count: 200).utf8))
        try await measure("Read 200 lines of 78 bytes", bytes: lines.readableBytes) { blackHole(try read(lines)) }

        var block = WireReader(limits: .init(lineLength: 1000, blockSize: 1 << 40))
        try block.beginBlock(size: 1 << 40)
        let piece = ByteBuffer(bytes: [UInt8](repeating: 0x78, count: 8 * 1024))
        await measure("Read 8 KiB of a block", bytes: piece.readableBytes) {
            var sent = 0
            while sent < piece.readableBytes {
                let rest = ByteView(offset: sent, length: piece.readableBytes - sent)
                sent += piece.withSpan(of: rest) { block.append($0) }
                while let view = block.nextBlockPiece() { blackHole(view) }
            }
        }

        let header = ByteBuffer(bytes: Array(Self.header.utf8))
        try await measure("Parse a header of 12 fields", bytes: header.readableBytes) { blackHole(try parse(header)) }
        let parsed = try parse(header)
        if let to = parsed.first(named: "To") {
            await measure("Parse 3 addresses") { blackHole(AddressList(parsing: to, in: parsed)) }
        }

        let base64 = ByteBuffer(bytes: Array(String(repeating: String(repeating: "QUJD", count: 19) + "\r\n", count: 100).utf8))
        var output = ByteBuffer(capacity: TransferDecoder.maximumOutput(for: base64.readableBytes))
        await measure("Decode 7.8 KB of base64", bytes: base64.readableBytes) {
            var decoder = TransferDecoder(.base64)
            base64.withReadableSpan { decoder.decode($0, into: &output) }
            blackHole(output.readableBytes)
            output.clear()
        }
    }

    /// Reads every line of `bytes`, and returns how many there are.
    static func read(_ bytes: ByteBuffer) throws -> Int {
        var reader = WireReader(limits: .init(lineLength: 1000, blockSize: 0))
        var count = 0
        try feed(bytes, to: &reader) { _, _ in
            count += 1
            return false
        }
        return count
    }

    static func parse(_ bytes: ByteBuffer) throws -> HeaderBlock {
        var reader = WireReader(limits: .init(lineLength: 1000, blockSize: 0))
        var parser = HeaderParser()
        try feed(bytes, to: &reader) { try parser.add($0, from: $1) }
        return parser.header
    }

    private static func feed(
        _ bytes: ByteBuffer, to reader: inout WireReader, _ body: (WireReader.Line, ByteBuffer) throws -> Bool
    ) throws {
        var sent = 0
        while sent < bytes.readableBytes {
            let rest = ByteView(offset: sent, length: bytes.readableBytes - sent)
            sent += bytes.withSpan(of: rest) { reader.append($0) }
            while let line = try reader.nextLine() { if try body(line, reader.buffer) { return } }
        }
    }

    static let header = """
        Return-Path: <ann@example.com>
        Received: from mail.example.com (mail.example.com [192.0.2.1])
         by mx.example.org with ESMTPS id abc123
         for <bob@example.org>; Wed, 23 Dec 2026 10:00:00 +0000
        DKIM-Signature: v=1; a=rsa-sha256; d=example.com; s=mail;
         h=from:to:subject:date; bh=47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU=
        From: Ann Lee <ann@example.com>
        To: Bob <bob@example.org>, "Lee, Cat" <cat@example.org>, dan@example.net
        Subject: Notes from the meeting
        Date: Wed, 23 Dec 2026 10:00:00 +0000
        Message-ID: <1234567890@mail.example.com>
        In-Reply-To: <0987654321@mx.example.org>
        MIME-Version: 1.0
        Content-Type: text/plain; charset=utf-8
        Content-Transfer-Encoding: quoted-printable

        """.split(separator: "\n", omittingEmptySubsequences: false).joined(separator: "\r\n") + "\r\n"
}
