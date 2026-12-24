package import HTTPCore
package import MailCore

/// The server sent something that isn't a reply. The connection can't be used any more.
///
/// It never holds text from the server.
package enum ReplyError: Error, Sendable, Equatable {
    case reader(WireReaderError)
    case tooManyLines(limit: Int)
    case malformed
}

/// The most a server may send in one reply. A reply takes at most `lines * lineLength` bytes of memory.
package struct ReplyLimits: Sendable, Equatable {
    /// Longest line. RFC 5321 section 4.5.3.1.5 allows 512 bytes; some servers send more.
    package var lineLength = 1000
    package var lines = 100

    package init() {}
}

/// An enhanced status code such as `5.1.1` (RFC 2034 and 3463).
package struct EnhancedStatus: Sendable, Equatable, CustomStringConvertible {
    package let category: Int
    package let subject: Int
    package let detail: Int

    package var description: String { "\(category).\(subject).\(detail)" }
}

/// One reply of an SMTP server.
package struct Reply: Sendable, Equatable {
    /// From 200 to 559. Every line of the reply had it.
    package fileprivate(set) var code = 0
    /// From the first line, if its first number agrees with ``code``.
    package fileprivate(set) var status: EnhancedStatus?
    /// The text of each line in ``bytes``, after the code.
    package fileprivate(set) var lines: [ByteView] = []
    package fileprivate(set) var bytes = ByteBuffer()
}

/// Turns the bytes from an SMTP server into replies, in bounded memory.
///
/// It does no I/O. Take replies with ``next()`` until it returns `nil`, then ``fill(isolation:_:)``
/// with more bytes. After an error it only repeats that error.
package struct ReplyReader: Sendable {
    private let limits: ReplyLimits
    private var reader: WireReader
    private var reply = Reply()
    private var failure: ReplyError?

    package init(limits: ReplyLimits = ReplyLimits()) {
        self.limits = limits
        reader = WireReader(limits: .init(lineLength: limits.lineLength, blockSize: 0))
    }

    /// Bytes came after the last reply. No command can be sent then: they would pass for its reply.
    package var hasUnreadBytes: Bool { !reader.buffer.isEmpty }

    /// Lets `body` append up to the given number of bytes, and returns its result. Call it only
    /// after ``next()`` returned `nil`.
    package mutating func fill<E: Error>(
        isolation: isolated (any Actor)? = #isolation,
        _ body: (inout ByteBuffer, _ maxLength: Int) async throws(E) -> Int
    ) async throws(E) -> Int {
        try await reader.fill(body)
    }

    /// Copies as much of `bytes` as fits and returns how many were taken.
    package mutating func append(_ bytes: Span<UInt8>) -> Int { reader.append(bytes) }

    /// The next reply, or `nil` when more bytes are needed.
    package mutating func next() throws(ReplyError) -> Reply? {
        if let failure { throw failure }
        do throws(ReplyError) {
            while true {
                let next: WireReader.Line?
                do { next = try reader.nextLine() } catch { throw .reader(error) }
                guard let line = next else { return nil }
                guard try add(line) else { continue }
                defer { reply = Reply() }
                return reply
            }
        } catch {
            failure = error
            throw error
        }
    }

    /// Adds a line, and returns whether it was the last one: `250-text` goes on, `250 text` and `250` end.
    private mutating func add(_ line: WireReader.Line) throws(ReplyError) -> Bool {
        // Other software may see a line end here where this client doesn't.
        guard !line.hasBareCR, !line.hasBareLF, !line.hasNUL else { throw .malformed }
        guard reply.lines.count < limits.lines else { throw .tooManyLines(limit: limits.lines) }
        let isFirst = reply.lines.isEmpty
        let start = reply.bytes.writerIndex
        let length = line.bytes.length
        reply.bytes.append(line.bytes, from: reader.buffer)

        guard length >= 3 else { throw .malformed }
        let digits = (0..<3).map { Int(reply.bytes.byte(at: start + $0)) - 0x30 }
        guard (2...5).contains(digits[0]), (0...5).contains(digits[1]), (0...9).contains(digits[2]) else { throw .malformed }
        let code = digits[0] * 100 + digits[1] * 10 + digits[2]
        guard isFirst || code == reply.code else { throw .malformed }
        reply.code = code

        let separator = length > 3 ? reply.bytes.byte(at: start + 3) : UInt8(ascii: " ")
        guard separator == UInt8(ascii: " ") || separator == UInt8(ascii: "-") else { throw .malformed }
        let text = ByteView(offset: start + min(4, length), length: max(0, length - 4))
        reply.lines.append(text)
        if isFirst { reply.status = Self.status(at: text, in: reply.bytes, category: digits[0]) }
        return separator == UInt8(ascii: " ")
    }

    /// Reads `5.1.1` followed by a space or the end.
    private static func status(at text: ByteView, in bytes: ByteBuffer, category: Int) -> EnhancedStatus? {
        var numbers = [0]
        var digits = 0
        for index in text.offset..<text.endOffset {
            switch bytes.byte(at: index) {
            case let byte where (0x30...0x39).contains(byte) && digits < 3:
                numbers[numbers.count - 1] = numbers[numbers.count - 1] * 10 + Int(byte - 0x30)
                digits += 1
                continue
            case UInt8(ascii: ".") where digits > 0 && numbers.count < 3:
                numbers.append(0)
                digits = 0
                continue
            case UInt8(ascii: " "): break
            default: return nil
            }
            break
        }
        guard numbers.count == 3, digits > 0, numbers[0] == category else { return nil }
        return EnhancedStatus(category: numbers[0], subject: numbers[1], detail: numbers[2])
    }
}
