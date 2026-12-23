package import HTTPCore

/// Finds the parts of a message (RFC 2046) in bounded memory.
///
/// The parser does no I/O: append bytes, take events until there are none, and repeat.
///
/// ```swift
/// var parser = MIMEParser()
/// while let piece = try await nextPiece() {
///     var taken = 0
///     while taken < piece.count {
///         taken += parser.append(piece.extracting(taken...))
///         while let event = try parser.next() { use(event, parser.buffer) }
///     }
/// }
/// parser.finish()
/// while let event = try parser.next() { use(event, parser.buffer) }
/// ```
///
/// Body bytes are exact and still encoded. The CRLF before a boundary belongs to the boundary
/// (RFC 2046 section 5.1.1); every other byte of a body is passed on, whatever its line lengths.
///
/// Where software is known to disagree, these are the choices made. All are reported as
/// ``MIMEIssues``:
///
/// - Only CRLF ends a line. A bare CR or LF is content, so a boundary after one doesn't count.
/// - After a boundary only spaces and tabs may follow, in a line of at most ``boundaryLineLimit``.
///   RFC 2046 lets readers ignore other text there, but then a boundary can't be told from a longer
///   one that starts with it.
/// - A boundary of any open multipart ends all parts inside it, also in the middle of a header. If
///   it fits several, the innermost counts.
/// - After its final boundary a multipart isn't opened again.
/// - Unknown transfer encodings make a part `application/octet-stream` (RFC 2045 section 6.4), so
///   not even a multipart is opened.
/// - A multipart said to be base64 or quoted-printable is read as if it weren't, because usually
///   only the label is wrong. An attached message said to be so usually is, so its body is passed
///   on: decode it and give it to another parser.
///
/// Memory is ``capacity`` bytes, one header, and a boundary for each open multipart.
package struct MIMEParser: Sendable {
    package enum Event: Sendable {
        case partStarted(MIMEPart)
        /// Bytes of the body of the part that started last, never empty, in ``MIMEParser/buffer``.
        /// The view is valid until the next ``MIMEParser/append(_:)``.
        case body(ByteView)
        case partEnded(MIMEPartEnd)
    }

    /// Longest usable boundary, in bytes. RFC 2046 allows 70.
    package static let boundaryLimit = 200
    /// Longest line taken as a boundary, not counting its CRLF. The rest of it can only be spaces.
    package static let boundaryLineLimit = 998

    package let limits: MIMELimits
    /// The bytes that views refer to.
    package private(set) var buffer: ByteBuffer
    /// Everything reported so far, for any part.
    package private(set) var issues: MIMEIssues = []
    /// Parts started so far.
    package private(set) var partCount = 0
    /// Bytes looked at while searching for line ends and boundaries, to show that the work is
    /// proportional to the message.
    package private(set) var bytesExamined = 0

    private enum Mode: Sendable { case header, content, finished }

    /// A part that hasn't ended.
    private struct OpenPart: Sendable {
        var index: Int
        var content: MIMEPart.Content
        var bodyOffset: Int
        var issues: MIMEIssues
        var childDefault = ContentType.Default.plainText
        var hasParts = false
        /// The final boundary was seen.
        var isClosed = false
    }

    /// A boundary line that was read, or the end of the message.
    private struct Closing: Sendable {
        /// The multipart it belongs to, or -1 at the end of the message.
        var level: Int
        var isFinal: Bool
        /// Where the bodies of the parts it ends stop.
        var bodyEnd: Int
    }

    private var mode = Mode.header
    private var open: [OpenPart] = []
    /// Those of ``open``, at the same indices.
    private var boundaries = Boundaries()
    private var closing: Closing?
    private var failure: MIMEParserError?
    private var hasEnded = false
    /// The message offset of the first unread byte in ``buffer``.
    private var offset = 0
    private var scan = ContentScan()

    private var headerParser: HeaderParser
    private var headerDefault = ContentType.Default.plainText
    private var headerIssues: MIMEIssues = []
    /// Bytes of the current header line already searched for its end.
    private var headerSearched = 0

    package init(limits: MIMELimits = MIMELimits()) {
        self.limits = limits
        headerParser = HeaderParser(limits: limits.header)
        buffer = ByteBuffer(capacity: Self.capacity(for: limits))
    }

    /// The buffer's fixed size: twice the most that is ever left unread, so that
    /// `ByteBuffer.discardReadBytes()` can always make room.
    package var capacity: Int { Self.capacity(for: limits) }

    private static func capacity(for limits: MIMELimits) -> Int {
        2 * max(limits.headerLineLength + 2, boundaryLineLimit + 4)
    }

    // MARK: Input

    /// Copies as much of `bytes` as fits and returns how many were taken: at least one if
    /// ``next()`` returned `nil` before. Invalidates every view.
    package mutating func append(_ bytes: Span<UInt8>) -> Int {
        precondition(!hasEnded, "MIMEParser.append called after finish")
        buffer.discardReadBytes()
        let count = min(capacity - buffer.writerIndex, bytes.count)
        buffer.append(contentsOf: bytes.extracting(first: count))
        return count
    }

    /// Says that the message has no more bytes. Take the remaining events afterwards.
    package mutating func finish() { hasEnded = true }

    // MARK: Events

    /// The next event, or `nil` when more bytes are needed or, after ``finish()``, at the end.
    ///
    /// Throws when a limit is exceeded, and again on every later call.
    package mutating func next() throws(MIMEParserError) -> Event? {
        if let failure { throw failure }
        do throws(MIMEParserError) {
            while true {
                if let closing {
                    if open.count - 1 > closing.level { return .partEnded(endPart(at: closing.bodyEnd)) }
                    self.closing = nil
                    try apply(closing)
                    continue
                }
                switch mode {
                case .finished:
                    return nil
                case .header:
                    guard try readHeaderLines() else { return nil }
                    if let part = try startPart() { return .partStarted(part) }
                case .content:
                    if let view = readContent() { return .body(view) }
                    if closing == nil { return nil }
                }
            }
        } catch {
            failure = error
            throw error
        }
    }

    private mutating func consume(_ count: Int) {
        buffer.moveReaderIndex(forwardBy: count)
        offset += count
    }

    private mutating func apply(_ closing: Closing) throws(MIMEParserError) {
        if closing.level < 0 {
            mode = .finished
        } else if closing.isFinal {
            open[closing.level].isClosed = true
            boundaries.isClosed[closing.level] = true
            startContent()
        } else {
            open[closing.level].hasParts = true
            startHeader(open[closing.level].childDefault)
            try checkPartCount()
        }
    }

    private func checkPartCount() throws(MIMEParserError) {
        guard partCount < limits.parts else { throw .tooManyParts(limit: limits.parts) }
    }

    private mutating func startContent() {
        mode = .content
        scan = ContentScan()
    }

    // MARK: Headers

    private mutating func startHeader(_ defaultType: ContentType.Default) {
        mode = .header
        headerParser = HeaderParser(limits: limits.header)
        headerDefault = defaultType
        headerIssues = []
        headerSearched = 0
    }

    /// Reads lines until the header is complete. Returns `false` when more bytes are needed.
    private mutating func readHeaderLines() throws(MIMEParserError) -> Bool {
        while true {
            if hasEnded, buffer.isEmpty {
                closing = Closing(level: -1, isFinal: true, bodyEnd: offset)
                return true
            }
            let limit = limits.headerLineLength
            var search = LineSearch(searched: headerSearched)
            var line = WireReader.Line(bytes: ByteView(offset: buffer.readerIndex, length: 0))
            var kind = Boundaries.Match.none
            var hidden = false
            var examined = 0
            let boundaries = boundaries
            let hasEnded = hasEnded
            let end = buffer.withReadableSpan { bytes in
                let end = search.lineEnd(in: bytes, from: 0, limit: limit, atEnd: hasEnded)
                if case .found(let length, _) = end {
                    kind = boundaries.match(bytes.extracting(0..<length), examined: &examined)
                    hidden = Self.inspect(bytes.extracting(0..<length), &line, boundaries, examined: &examined)
                }
                return end
            }
            bytesExamined += search.examined + examined
            headerSearched = search.searched

            switch end {
            case .needsMore:
                return false
            case .tooLong:
                throw .headerLineTooLong(limit: limit)
            case .found(let length, let ending):
                headerSearched = 0
                if case .boundary(let level, let isFinal) = kind {
                    closing = Closing(level: level, isFinal: isFinal, bodyEnd: offset - 2)
                    consume(length + ending)
                    return true
                }
                if kind == .afterEnd { headerIssues.insert(.boundaryAfterEnd) }
                if kind == .hidden || hidden { headerIssues.insert(.hiddenBoundary) }
                line.bytes.length = length
                let isDone: Bool
                do throws(HeaderError) { isDone = try headerParser.add(line, from: buffer) } catch { throw .header(error) }
                consume(length + ending)
                if isDone { return true }
            }
        }
    }

    /// Notes the unusual bytes of a header line, and returns whether a boundary follows a bare CR or
    /// LF in it.
    private static func inspect(
        _ bytes: Span<UInt8>, _ line: inout WireReader.Line, _ boundaries: borrowing Boundaries, examined: inout Int
    ) -> Bool {
        var hidden = false
        examined += bytes.count
        for index in bytes.indices {
            switch bytes[index] {
            case 0: line.hasNUL = true
            case 0x0D: line.hasBareCR = true
            case 0x0A: line.hasBareLF = true
            default: continue
            }
            if bytes[index] != 0, boundaries.areStart(of: bytes.extracting((index + 1)...), examined: &examined) { hidden = true }
        }
        return hidden
    }

    /// Opens the part whose header was read. Returns `nil` for an attached message that is empty.
    private mutating func startPart() throws(MIMEParserError) -> MIMEPart? {
        let header = headerParser.header
        // An empty line was read unless something else ended the header.
        if closing != nil, header.fields.isEmpty, open.last?.content == .message { return nil }
        try checkPartCount()

        let type = ContentType(in: header, default: headerDefault)
        let disposition = ContentDisposition(in: header)
        let encoding = ContentTransferEncoding(in: header)
        var openedDelimiter: [UInt8] = []
        var part = OpenPart(index: partCount, content: .bytes, bodyOffset: offset, issues: headerIssues)
        if let closing { part.bodyOffset = max(0, closing.level < 0 ? closing.bodyEnd : closing.bodyEnd + 2) }
        if type.isDoubtful || disposition?.isDoubtful == true || encoding.isDoubtful { part.issues.insert(.doubtfulHeader) }
        if header.fields.contains(where: { $0.isMalformed || $0.hasSpaceBeforeColon || $0.hasNUL || $0.hasBareCR || $0.hasBareLF }) {
            part.issues.insert(.malformedHeader)
        }

        let isMessage = type.matches("message", "rfc822") || type.matches("message", "global")
        let isEncoded = encoding.decoding != .identity
        if encoding.isUnknown {
            part.issues.insert(.unknownEncoding)
        } else if type.matches("multipart") {
            if isEncoded { part.issues.insert(.encodedContainer) }
            if let delimiter = delimiter(of: type, in: header, issues: &part.issues) {
                if open.count < limits.nesting {
                    part.content = .parts
                    openedDelimiter = delimiter
                    part.childDefault = type.matches("multipart", "digest") ? .message : .plainText
                } else {
                    part.issues.insert(.tooDeep)
                }
            } else {
                part.issues.insert(.unusableBoundary)
            }
        } else if isMessage {
            if isEncoded {
                part.issues.insert(.encodedContainer)
            } else if open.count < limits.nesting {
                part.content = .message
            } else {
                part.issues.insert(.tooDeep)
            }
        }

        partCount += 1
        issues.formUnion(part.issues)
        let started = MIMEPart(
            index: part.index, depth: open.count, header: header, type: type, disposition: disposition, encoding: encoding,
            content: part.content, issues: part.issues, bodyOffset: part.bodyOffset)
        open.append(part)
        boundaries.append(openedDelimiter)
        if part.content == .message { startHeader(.plainText) } else { startContent() }
        return started
    }

    /// `--` and the boundary of a multipart, or `nil` if it can't be used.
    private func delimiter(of type: ContentType, in header: HeaderBlock, issues: inout MIMEIssues) -> [UInt8]? {
        guard let parameter = type.parameters.first(named: "boundary") else { return nil }
        var isDoubtful = parameter.charset != nil || parameter.language != nil
        var delimiter: [UInt8] = [0x2D, 0x2D]
        let isUsable = type.bytes.withSpan(of: parameter.value) { value in
            // Spaces at the end get lost on the way, and RFC 2046 forbids them.
            var end = value.count
            while end > 0, Boundaries.isSpace(value[end - 1]) { end -= 1 }
            if end < value.count || end > 70 { isDoubtful = true }
            guard end > 0, end <= Self.boundaryLimit else { return false }
            for index in 0..<end {
                let byte = value[index]
                if byte == 0x0D || byte == 0x0A { return false }
                if !Self.isBoundaryByte(byte) { isDoubtful = true }
                delimiter.append(byte)
            }
            return true
        }
        guard isUsable else { return nil }

        // Continued and extended parameters look like plain ones after parsing, but software
        // without RFC 2231 doesn't see them.
        if let field = header.first(named: "Content-Type") {
            header.bytes.withSpan(of: field.rawValue) { if Self.containsExtendedBoundary($0) { isDoubtful = true } }
        }
        let final = delimiter + [0x2D, 0x2D]
        for other in boundaries.open where !other.isEmpty {
            if other == delimiter || other == final || other + [0x2D, 0x2D] == delimiter {
                isDoubtful = true
            }
        }
        if isDoubtful { issues.insert(.doubtfulBoundary) }
        return delimiter
    }

    /// `bchars` of RFC 2046 section 5.1.1.
    private static func isBoundaryByte(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: true
        case 0x20, 0x27, 0x28, 0x29, 0x2B, 0x5F, 0x2C, 0x2D, 0x2E, 0x2F, 0x3A, 0x3D, 0x3F: true   // space '()+_,-./:=?
        default: false
        }
    }

    /// Whether `boundary*` occurs in the field.
    private static func containsExtendedBoundary(_ field: Span<UInt8>) -> Bool {
        let name = Array("boundary*".utf8)
        guard field.count >= name.count else { return false }
        for start in 0...(field.count - name.count) {
            var length = 0
            while length < name.count, MIMEScanner.lowercased(field[start + length]) == name[length] { length += 1 }
            if length == name.count { return true }
        }
        return false
    }

    private mutating func endPart(at bodyEnd: Int) -> MIMEPartEnd {
        var part = open.removeLast()
        boundaries.removeLast()
        if part.content == .parts {
            if !part.isClosed { part.issues.insert(.missingEnd) }
            if !part.hasParts { part.issues.insert(.noParts) }
        }
        issues.formUnion(part.issues)
        return MIMEPartEnd(
            index: part.index, depth: open.count, bodySize: max(0, bodyEnd - part.bodyOffset), issues: part.issues)
    }

    // MARK: Bodies

    /// Reads on in the body of the innermost open part, up to the next boundary line. Returns
    /// bytes to pass on, or `nil` when more are needed or ``closing`` was set.
    private mutating func readContent() -> ByteView? {
        let top = open.count - 1
        while true {
            if hasEnded, buffer.isEmpty {
                closing = Closing(level: -1, isFinal: true, bodyEnd: offset)
                return nil
            }
            let boundaries = boundaries
            let hasEnded = hasEnded
            let step = buffer.withReadableSpan { scan.advance(in: $0, boundaries: boundaries, atEnd: hasEnded) }
            bytesExamined += step.examined
            open[top].issues.formUnion(step.issues)

            if step.count > 0 {
                let view = ByteView(offset: buffer.readerIndex, length: step.count)
                consume(step.count)
                if open[top].content == .bytes { return view }
                noteDroppedText(view)
            } else if let line = step.boundary {
                closing = Closing(level: line.level, isFinal: line.isFinal, bodyEnd: offset + line.start - 2)
                consume(line.end)
                return nil
            } else {
                return nil
            }
        }
    }

    private mutating func noteDroppedText(_ view: ByteView) {
        let top = open.count - 1
        let issue = open[top].isClosed ? MIMEIssues.textAfterParts : .textBeforeParts
        guard !open[top].issues.contains(issue) else { return }
        let hasText = buffer.withSpan(of: view) { bytes in
            for index in bytes.indices where !Boundaries.isSpace(bytes[index]) && bytes[index] != 0x0D && bytes[index] != 0x0A {
                return true
            }
            return false
        }
        if hasText { open[top].issues.insert(issue) }
    }
}

/// Searches one line for its CRLF, looking at each byte once however the input arrives.
private struct LineSearch: Sendable {
    enum End: Equatable {
        /// The line's length without its ending, and the ending's: 2, or 0 at the end of input.
        case found(length: Int, ending: Int)
        case needsMore
        /// More than the limit, not counting a CRLF.
        case tooLong
    }

    /// Bytes of the line already searched.
    var searched = 0
    var examined = 0

    mutating func lineEnd(in bytes: Span<UInt8>, from start: Int, limit: Int, atEnd: Bool) -> End {
        let end = min(bytes.count, start + limit + 2)
        var index = start + searched
        let first = index
        defer { examined += index - first }
        while index < end {
            index += 1
            if bytes[index - 1] == 0x0A, index - 2 >= start, bytes[index - 2] == 0x0D {
                searched = 0
                return .found(length: index - 2 - start, ending: 2)
            }
        }
        searched = end - start
        // A CR at the end may still be the start of the CRLF.
        let lastIsCR = searched > 0 && bytes[end - 1] == 0x0D && !atEnd
        if searched - (lastIsCR ? 1 : 0) > limit {
            searched = 0
            return .tooLong
        }
        guard atEnd else { return .needsMore }
        let length = searched
        searched = 0
        return .found(length: length, ending: 0)
    }
}

/// The boundaries that can end the current part.
private struct Boundaries: Sendable {
    enum Match: Equatable {
        case none
        case boundary(level: Int, isFinal: Bool)
        /// The boundary of a multipart that had its final one.
        case afterEnd
        /// It starts with a boundary, but isn't one.
        case hidden
    }

    /// `--` and the boundary for each open part, empty for one that isn't a multipart.
    private(set) var open: [[UInt8]] = []
    var isClosed: [Bool] = []
    /// The longest text ``areStart(of:examined:)`` needs.
    private(set) var longest = 0

    mutating func append(_ delimiter: [UInt8]) {
        open.append(delimiter)
        isClosed.append(false)
        longest = max(longest, delimiter.count)
    }

    mutating func removeLast() {
        open.removeLast()
        isClosed.removeLast()
        longest = open.reduce(0) { max($0, $1.count) }
    }

    var isEmpty: Bool { longest == 0 }

    static func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 }

    /// Compares a line, without its CRLF, with every boundary. The number of them is limited by
    /// ``MIMELimits/nesting`` and their length, so the work is proportional to the line's length.
    func match(_ line: Span<UInt8>, examined: inout Int) -> Match {
        guard !isEmpty, line.count > 2, line[0] == 0x2D, line[1] == 0x2D else { return .none }
        var end = line.count
        while end > 0, Self.isSpace(line[end - 1]) { end -= 1 }
        examined += line.count - end
        // Longer lines are never boundaries, only possibly mistaken for them.
        let canMatch = line.count <= MIMEParser.boundaryLineLimit
        var found = Match.none
        for level in open.indices.reversed() where !open[level].isEmpty {
            let delimiter = open[level]
            guard Self.starts(line, with: delimiter, examined: &examined) else { continue }
            let isExact = end == delimiter.count
            let isFinal = end == delimiter.count + 2 && line[end - 1] == 0x2D && line[end - 2] == 0x2D
            if canMatch, isExact || isFinal {
                if !isClosed[level] { return .boundary(level: level, isFinal: isFinal) }
                found = .afterEnd
            } else if found == .none {
                found = .hidden
            }
        }
        return found
    }

    /// Whether `bytes` start with a boundary.
    func areStart(of bytes: Span<UInt8>, examined: inout Int) -> Bool {
        guard !isEmpty, bytes.count > 2, bytes[0] == 0x2D, bytes[1] == 0x2D else { return false }
        for delimiter in open where !delimiter.isEmpty && Self.starts(bytes, with: delimiter, examined: &examined) { return true }
        return false
    }

    private static func starts(_ bytes: Span<UInt8>, with delimiter: [UInt8], examined: inout Int) -> Bool {
        guard bytes.count >= delimiter.count else { return false }
        for index in delimiter.indices {
            examined += 1
            if bytes[index] != delimiter[index] { return false }
        }
        return true
    }
}

/// Finds the next boundary line in a body, as a stream.
private struct ContentScan: Sendable {
    /// What the next byte follows.
    private enum Position: Sendable {
        /// A CRLF, of which this many bytes are held back at the front of the input: 2, or 0 if it
        /// ended the header or a boundary line.
        case lineStart(held: Int)
        /// A bare CR or LF.
        case afterBareEnding
        case inLine
    }

    struct Step {
        /// Bytes at the front that are certainly content.
        var count = 0
        /// Set only when ``count`` is 0.
        var boundary: (level: Int, isFinal: Bool, start: Int, end: Int)?
        var issues: MIMEIssues = []
        var examined = 0
    }

    private var position = Position.lineStart(held: 0)
    private var search = LineSearch()

    /// Looks through `bytes`, whose first `Step.count` must then be removed. If that is 0 and
    /// there is no boundary, more bytes are needed.
    mutating func advance(in bytes: Span<UInt8>, boundaries: Boundaries, atEnd: Bool) -> Step {
        var step = Step()
        var index = 0
        search.examined = 0
        while true {
            switch position {
            case .lineStart(let held):
                let start = index + held
                switch Self.canStartBoundary(bytes, start, boundaries, atEnd: atEnd) {
                case nil:
                    step.count = index
                    return finished(step)
                case false?:
                    index = start
                    position = .inLine
                case true?:
                    let limit = MIMEParser.boundaryLineLimit
                    let match: Boundaries.Match
                    var end = start
                    switch search.lineEnd(in: bytes, from: start, limit: limit, atEnd: atEnd) {
                    case .needsMore:
                        step.count = index
                        return finished(step)
                    case .tooLong:
                        match = boundaries.match(bytes.extracting(start..<(start + limit + 1)), examined: &step.examined)
                    case .found(let length, let ending):
                        match = boundaries.match(bytes.extracting(start..<(start + length)), examined: &step.examined)
                        end = start + length + ending
                    }
                    if case .boundary(let level, let isFinal) = match {
                        // Pass on what comes before it first, and find it again.
                        if index > 0 { step.count = index } else { step.boundary = (level, isFinal, start, end) }
                        return finished(step)
                    }
                    if match == .afterEnd { step.issues.insert(.boundaryAfterEnd) }
                    if match == .hidden { step.issues.insert(.hiddenBoundary) }
                    index = start
                    position = .inLine
                }

            case .afterBareEnding:
                switch Self.canStartBoundary(bytes, index, boundaries, atEnd: atEnd) {
                case nil:
                    step.count = index
                    return finished(step)
                case false?:
                    break
                case true?:
                    var end = index + search.searched
                    let limit = min(bytes.count, index + boundaries.longest)
                    let first = end
                    while end < limit, bytes[end] != 0x0D, bytes[end] != 0x0A { end += 1 }
                    step.examined += end - first
                    if end == bytes.count, end < index + boundaries.longest, !atEnd {
                        search.searched = end - index
                        step.count = index
                        return finished(step)
                    }
                    search.searched = 0
                    if boundaries.areStart(of: bytes.extracting(index..<end), examined: &step.examined) {
                        step.issues.insert(.hiddenBoundary)
                    }
                }
                position = .inLine

            case .inLine:
                let first = index
                while index < bytes.count, bytes[index] != 0x0D, bytes[index] != 0x0A { index += 1 }
                step.examined += index - first
                guard index < bytes.count else {
                    step.count = index
                    return finished(step)
                }
                if bytes[index] == 0x0A {
                    index += 1
                    position = .afterBareEnding
                } else if index + 1 < bytes.count {
                    if bytes[index + 1] == 0x0A {
                        position = .lineStart(held: 2)
                    } else {
                        index += 1
                        position = .afterBareEnding
                    }
                } else {
                    // A CR at the end may be the start of a CRLF, which may belong to a boundary.
                    step.count = atEnd ? index + 1 : index
                    return finished(step)
                }
            }
        }
    }

    /// Adds the line search's work.
    private func finished(_ step: Step) -> Step {
        var step = step
        step.examined += search.examined
        return step
    }

    /// Whether the bytes at `start` begin with `--`, or `nil` if it isn't known yet.
    private static func canStartBoundary(_ bytes: Span<UInt8>, _ start: Int, _ boundaries: Boundaries, atEnd: Bool) -> Bool? {
        if boundaries.isEmpty { return false }
        for index in start..<(start + 2) {
            guard index < bytes.count else { return atEnd ? false : nil }
            if bytes[index] != 0x2D { return false }
        }
        return true
    }
}
