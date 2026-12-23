package import HTTPCore

/// Why a ``WireReader`` stopped.
package enum WireReaderError: Error, Sendable, Equatable {
    /// A line has more bytes than the limit, not counting its CRLF.
    case lineTooLong(limit: Int)
    /// A block was announced with an invalid size, or one over the limit.
    case blockSizeRefused(size: Int, limit: Int)
    /// A line or a new block was asked for before the current block was read to its end.
    case blockUnfinished(remaining: Int)
}

/// Splits received bytes into CRLF lines and counted blocks, in bounded memory.
///
/// IMAP and SMTP mix short lines with blocks whose size is announced first, such as an IMAP
/// literal. The reader does no I/O: fill it, take what is complete, and repeat.
///
/// ```swift
/// while true {
///     if let line = try reader.nextLine() { use(line, reader.buffer); continue }
///     if try await reader.fill({ try await transport.receive(into: &$0, maxLength: $1) }) == 0 { break }
/// }
/// ```
///
/// Views point into ``buffer`` and stay valid until the next ``fill(isolation:_:)`` or
/// ``append(_:)``. The buffer is allocated once and never grows: ``capacity`` bytes, about twice
/// the longest line.
package struct WireReader: Sendable {
    /// The most the reader accepts.
    package struct Limits: Sendable, Equatable {
        /// Longest line in bytes, not counting its CRLF.
        package var lineLength: Int
        /// Largest counted block in bytes. Blocks are read in pieces, so this doesn't cost memory.
        package var blockSize: Int

        package init(lineLength: Int, blockSize: Int) {
            precondition(lineLength > 0 && lineLength <= 1 << 30 && blockSize >= 0, "WireReader limits out of range")
            self.lineLength = lineLength
            self.blockSize = blockSize
        }
    }

    /// A complete line. The reader reports unusual bytes; each protocol decides what to refuse.
    package struct Line: Sendable, Equatable {
        /// The line in ``WireReader/buffer``, without its CRLF.
        package var bytes: ByteView
        /// The line has a CR that is not followed by LF.
        package var hasBareCR = false
        /// The line has an LF that doesn't follow a CR.
        package var hasBareLF = false
        /// The line has a zero byte.
        package var hasNUL = false
    }

    package let limits: Limits
    /// The received bytes that views refer to.
    package private(set) var buffer: ByteBuffer
    /// Bytes of the current block not yet returned; zero when no block is open.
    package private(set) var blockRemaining = 0
    /// Total bytes looked at while searching for line ends, to show that none is searched twice.
    package private(set) var bytesExamined = 0

    /// Bytes after the buffer's reader index already searched for the current line's end.
    private var searched = 0
    /// What has been seen so far in the current line.
    private var pending = Line(bytes: ByteView(offset: 0, length: 0))

    package init(limits: Limits) {
        self.limits = limits
        buffer = ByteBuffer(capacity: Self.capacity(for: limits))
    }

    /// The buffer's fixed size.
    ///
    /// Twice the longest line with its CRLF. An unfinished line is then never larger than the
    /// consumed space in front of it once the buffer is full, which is when
    /// `ByteBuffer.discardReadBytes()` can move it to the front.
    package var capacity: Int { Self.capacity(for: limits) }

    private static func capacity(for limits: Limits) -> Int { 2 * (limits.lineLength + 2) }

    // MARK: Filling

    /// Lets `body` append up to the given number of bytes, and returns its result.
    ///
    /// Call it only after ``nextLine()`` or ``nextBlockPiece()`` returned `nil`; there is always
    /// room then. Invalidates every view.
    package mutating func fill<E: Error>(
        isolation: isolated (any Actor)? = #isolation,
        _ body: (inout ByteBuffer, _ maxLength: Int) async throws(E) -> Int
    ) async throws(E) -> Int {
        let room = makeRoom()
        precondition(room > 0, "WireReader.fill called with complete input still unread")
        return try await body(&buffer, room)
    }

    /// Copies as much of `bytes` as fits and returns how many were taken. Invalidates every view.
    package mutating func append(_ bytes: Span<UInt8>) -> Int {
        let count = min(makeRoom(), bytes.count)
        buffer.append(contentsOf: bytes.extracting(first: count))
        return count
    }

    private mutating func makeRoom() -> Int {
        buffer.discardReadBytes()
        return capacity - buffer.writerIndex
    }

    // MARK: Lines

    /// The next complete line, or `nil` when more bytes are needed.
    ///
    /// Throws as soon as the line is known to be too long, and again on every later call: the
    /// stream can't be read further.
    package mutating func nextLine() throws(WireReaderError) -> Line? {
        guard blockRemaining == 0 else { throw .blockUnfinished(remaining: blockRemaining) }
        let start = searched
        var line = pending
        // A line that fits ends within this many bytes.
        let end = min(buffer.readableBytes, limits.lineLength + 2)
        var length: Int?
        var lastIsCR = false
        buffer.withReadableSpan { bytes in
            var index = start
            var previousIsCR = index > 0 && bytes[index - 1] == 0x0D
            while index < end {
                let byte = bytes[index]
                index += 1
                if byte == 0x0A {
                    if previousIsCR {
                        length = index - 2
                        break
                    }
                    line.hasBareLF = true
                } else {
                    if previousIsCR { line.hasBareCR = true }
                    if byte == 0 { line.hasNUL = true }
                }
                previousIsCR = byte == 0x0D
            }
            searched = index
            lastIsCR = previousIsCR
        }
        bytesExamined += searched - start

        if let length {
            line.bytes = ByteView(offset: buffer.readerIndex, length: length)
            buffer.moveReaderIndex(forwardBy: length + 2)
            startLine()
            return line
        }
        pending = line
        // A CR at the end may still be the start of the CRLF, so it doesn't count yet.
        if searched - (lastIsCR ? 1 : 0) > limits.lineLength {
            throw .lineTooLong(limit: limits.lineLength)
        }
        return nil
    }

    private mutating func startLine() {
        searched = 0
        pending = Line(bytes: ByteView(offset: 0, length: 0))
    }

    // MARK: Counted blocks

    /// Starts a block of exactly `size` bytes at the current position, usually right after the
    /// line that announced it. Refuses the size before any of the block is read.
    package mutating func beginBlock(size: Int) throws(WireReaderError) {
        guard blockRemaining == 0 else { throw .blockUnfinished(remaining: blockRemaining) }
        guard size >= 0, size <= limits.blockSize else {
            throw .blockSizeRefused(size: size, limit: limits.blockSize)
        }
        blockRemaining = size
        startLine()
    }

    /// The next bytes of the block, never empty, or `nil` when more bytes are needed or the
    /// block is finished (``blockRemaining`` is zero).
    package mutating func nextBlockPiece() -> ByteView? {
        let count = min(blockRemaining, buffer.readableBytes)
        guard count > 0 else { return nil }
        let piece = ByteView(offset: buffer.readerIndex, length: count)
        buffer.moveReaderIndex(forwardBy: count)
        blockRemaining -= count
        return piece
    }
}
