package import HTTPCore
package import MailCore

/// The most a server may send in one response.
package struct ResponseLimits: Sendable, Equatable {
    /// Longest line. Lines have no limit in IMAP, and one search result can have many numbers.
    package var lineLength = 128 * 1024
    /// Bytes kept of one response, without the literals that are handed on.
    package var responseSize = 512 * 1024
    /// Longest literal that is kept, such as a subject.
    package var literalSize = 64 * 1024
    package var literals = 1000
    /// Largest body section.
    package var sectionSize = 64 * 1024 * 1024
    /// Entries in one list, such as search results, recipients or message parts.
    package var items = 20_000
    /// Lists inside lists, such as parts inside parts.
    package var nesting = 40

    package init() {}
}

/// The server sent something that can't be read. The connection can't be used any more.
///
/// It never holds text from the server.
package enum ResponseError: Error, Sendable, Equatable {
    package enum Limit: Sendable, Equatable { case responseSize, literalSize, literals, sectionSize, items, nesting }

    case reader(WireReaderError)
    case overLimit(Limit)
    case malformed
}

/// Turns the bytes from an IMAP server into responses, in bounded memory.
///
/// It does no I/O. Take results with ``next()`` until it returns `nil`, then ``fill(isolation:_:)``
/// with more bytes. After an error it only repeats that error.
package struct ResponseReader: Sendable {
    package enum Output: Sendable, Equatable {
        /// The bytes of a body section follow. Its ``FetchedMessage`` comes after them, and only
        /// that says for certain which message they belong to.
        case sectionStart(messageNumber: UInt32, size: Int)
        /// Some of them, in ``ResponseReader/buffer``, valid until the next fill.
        case sectionPiece(ByteView)
        case response(Response)
    }

    private enum State {
        case line
        /// In a literal; `isKept` if it goes into the response.
        case literal(isKept: Bool)
        case failed(ResponseError)
    }

    private let limits: ResponseLimits
    private var reader: WireReader
    private var state = State.line
    private var response = Response()
    /// The literals in the response so far, in order.
    private var literals: [ResponseCursor.Literal] = []

    package init(limits: ResponseLimits = ResponseLimits()) {
        self.limits = limits
        reader = WireReader(limits: .init(lineLength: limits.lineLength, blockSize: max(limits.sectionSize, limits.literalSize)))
    }

    /// The received bytes that ``Output/sectionPiece(_:)`` points into.
    package var buffer: ByteBuffer { reader.buffer }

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

    /// The next result, or `nil` when more bytes are needed.
    package mutating func next() throws(ResponseError) -> Output? {
        do throws(ResponseError) {
            return try advance()
        } catch {
            state = .failed(error)
            throw error
        }
    }

    private mutating func advance() throws(ResponseError) -> Output? {
        while true {
            switch state {
            case .failed(let error):
                throw error
            case .literal(let isKept):
                if reader.blockRemaining == 0 {
                    state = .line
                    continue
                }
                guard let piece = reader.nextBlockPiece() else { return nil }
                guard isKept else { return .sectionPiece(piece) }
                response.bytes.append(piece, from: reader.buffer)
            case .line:
                let next: WireReader.Line?
                do { next = try reader.nextLine() } catch { throw .reader(error) }
                guard let line = next else { return nil }
                if let output = try add(line) { return output }
            }
        }
    }

    /// Adds a line to the response, and returns the response if that ends it.
    private mutating func add(_ line: WireReader.Line) throws(ResponseError) -> Output? {
        // Other software may see a line end here where this client doesn't.
        guard !line.hasBareCR, !line.hasBareLF, !line.hasNUL else { throw .malformed }
        guard response.bytes.readableBytes + line.bytes.length + 2 <= limits.responseSize else { throw .overLimit(.responseSize) }
        let start = response.bytes.writerIndex
        response.bytes.append(line.bytes, from: reader.buffer)

        let content = ByteView(offset: start, length: line.bytes.length)
        if let size = announcedLiteral(at: content), !ResponseCursor.isFreeText(response.bytes) {
            guard literals.count < limits.literals else { throw .overLimit(.literals) }
            let section = sectionMessageNumber(before: size.start, from: start)
            let limit = section == nil ? limits.literalSize : limits.sectionSize
            guard size.value <= limit else { throw .overLimit(section == nil ? .literalSize : .sectionSize) }
            if section == nil {
                guard response.bytes.readableBytes + size.value + 2 <= limits.responseSize else { throw .overLimit(.responseSize) }
            }
            response.bytes.append("\r\n")
            literals.append(.init(offset: response.bytes.writerIndex, size: size.value, isKept: section == nil))
            do { try reader.beginBlock(size: size.value) } catch { throw .reader(error) }
            state = .literal(isKept: section == nil)
            return section.map { .sectionStart(messageNumber: $0, size: size.value) }
        }

        var cursor = ResponseCursor(bytes: response.bytes, literals: literals, limits: limits)
        response.content = try cursor.response()
        response.bytes = cursor.bytes
        defer {
            response = Response()
            literals.removeAll(keepingCapacity: true)
        }
        return .response(response)
    }

    /// The size in a `{123}` at the end of `line`, and where that starts.
    private func announcedLiteral(at line: ByteView) -> (value: Int, start: Int)? {
        guard line.length >= 3, response.bytes.byte(at: line.endOffset - 1) == UInt8(ascii: "}") else { return nil }
        var index = line.endOffset - 2
        while index > line.offset, ResponseCursor.isDigit(response.bytes.byte(at: index)) { index -= 1 }
        guard response.bytes.byte(at: index) == UInt8(ascii: "{") else { return nil }
        let digits = ByteView(offset: index + 1, length: line.endOffset - index - 2)
        guard digits.length > 0 else { return nil }
        // A size that doesn't fit is over every limit.
        let value = digits.decimalValue(in: response.bytes).flatMap { Int(exactly: $0) } ?? .max
        return (value, index)
    }

    /// The message number if the bytes before `end` are `BODY[…] ` in a `FETCH` response, so the
    /// literal that follows is part of a message.
    private func sectionMessageNumber(before end: Int, from start: Int) -> UInt32? {
        let bytes = response.bytes
        var index = end - 1
        guard index > start, bytes.byte(at: index) == UInt8(ascii: " ") else { return nil }
        index -= 1
        if bytes.byte(at: index) == UInt8(ascii: ">") {
            repeat { index -= 1 } while index > start && ResponseCursor.isDigit(bytes.byte(at: index))
            guard index > start, bytes.byte(at: index) == UInt8(ascii: "<") else { return nil }
            index -= 1
        }
        guard bytes.byte(at: index) == UInt8(ascii: "]") else { return nil }
        while index > start, bytes.byte(at: index) != UInt8(ascii: "[") { index -= 1 }
        // At least the `(` or space before `BODY`.
        guard index - 5 >= start else { return nil }
        let before = bytes.byte(at: index - 5)
        guard before == UInt8(ascii: "(") || before == UInt8(ascii: " "),
              ByteView(offset: index - 4, length: 4).equalsCaseInsensitive("BODY", in: bytes) else { return nil }
        return ResponseCursor.fetchedNumber(bytes)
    }
}
