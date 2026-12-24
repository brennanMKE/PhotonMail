import HTTPCore

/// Why a message's bytes were refused. Holds no text from the message.
package enum BodyError: Error, Sendable, Equatable {
    /// A CR without an LF, or an LF without a CR. Servers disagree on whether that ends a line, which
    /// lets a message end early and a second one follow it (SMTP smuggling).
    case bareLineBreak
    case nul
    /// A line has more than 998 bytes, which servers may cut.
    case lineTooLong
    /// The message has bytes that aren't ASCII and no address that needs `SMTPUTF8`.
    case notASCII
    /// It doesn't end in CRLF.
    case unfinishedLine
    /// It has more or fewer bytes than its ``Envelope`` says.
    case sizeMismatch
}

/// Prepares a message for `DATA` (RFC 5321 section 4.5.2), in pieces and in constant memory.
///
/// A line that starts with a dot gets another one, so no line of the message can be the dot that ends
/// it. After an error nothing more may be sent.
struct BodyEncoder: Sendable, Equatable {
    /// RFC 5321 section 4.5.3.1.6, without the CRLF. An added dot doesn't count.
    static let lineLimit = 998

    let size: Int
    let allowsUTF8: Bool
    private var count = 0
    private var lineLength = 0
    private var previousIsCR = false

    init(size: Int, allowsUTF8: Bool) {
        self.size = size
        self.allowsUTF8 = allowsUTF8
    }

    /// Appends `piece` to `output`. If it throws, throw `output` away.
    mutating func add(_ piece: ByteView, in source: ByteBuffer, to output: inout ByteBuffer) throws(BodyError) {
        guard piece.length <= size - count else { throw .sizeMismatch }
        count += piece.length
        // What isn't copied yet.
        var start = piece.offset
        for index in piece.offset..<piece.endOffset {
            let byte = source.byte(at: index)
            if previousIsCR {
                guard byte == 0x0A else { throw .bareLineBreak }
                previousIsCR = false
                lineLength = 0
                continue
            }
            switch byte {
            case 0x0D:
                previousIsCR = true
                continue
            case 0x0A: throw .bareLineBreak
            case 0: throw .nul
            case 0x80... where !allowsUTF8: throw .notASCII
            case 0x2E where lineLength == 0:
                output.append(ByteView(offset: start, length: index - start), from: source)
                output.append(0x2E)
                start = index
            default: break
            }
            lineLength += 1
            guard lineLength <= Self.lineLimit else { throw .lineTooLong }
        }
        output.append(ByteView(offset: start, length: piece.endOffset - start), from: source)
    }

    /// Checks that the message is complete, so that the final dot may follow.
    func finish() throws(BodyError) {
        guard !previousIsCR else { throw .bareLineBreak }
        guard count == size else { throw .sizeMismatch }
        guard lineLength == 0, count > 0 else { throw .unfinishedLine }
    }
}
