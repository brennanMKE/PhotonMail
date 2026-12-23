package import HTTPCore

/// The most a message header may hold.
package struct HeaderLimits: Sendable, Equatable {
    /// Bytes in the whole header, counting line endings.
    package var bytes: Int
    /// Fields, counting malformed lines.
    package var fields: Int
    /// Lines in one folded field.
    package var linesPerField: Int

    package init(bytes: Int = 256 * 1024, fields: Int = 1000, linesPerField: Int = 1000) {
        self.bytes = bytes
        self.fields = fields
        self.linesPerField = linesPerField
    }
}

/// The header went over a limit.
package enum HeaderError: Error, Sendable, Equatable {
    case tooManyBytes(limit: Int)
    case tooManyFields(limit: Int)
    case tooManyLinesInField(limit: Int)
}

/// A message or part header: its fields in order, with the bytes they came from.
package struct HeaderBlock: Sendable {
    /// One field, or a line that isn't one.
    package struct Field: Sendable, Equatable {
        /// The name as written, or an empty view for a malformed line.
        package fileprivate(set) var name: ByteView
        /// Everything after the colon, with folds as received. For a malformed line, the line.
        package fileprivate(set) var rawValue: ByteView
        /// Number of lines, more than one when folded.
        package fileprivate(set) var lineCount = 1
        /// Not a header field: no colon, an invalid name, or a continuation of nothing.
        package fileprivate(set) var isMalformed = false
        /// Obsolete `Name : value` syntax. Other software may read the name differently.
        package fileprivate(set) var hasSpaceBeforeColon = false
        package fileprivate(set) var hasNUL = false
        /// Has a CR that isn't part of a CRLF.
        package fileprivate(set) var hasBareCR = false
        /// Has an LF that isn't part of a CRLF.
        package fileprivate(set) var hasBareLF = false
    }

    /// The header as received, with a CRLF after every line. Views in ``fields`` point here.
    package fileprivate(set) var bytes = ByteBuffer()
    /// Fields and malformed lines in the order received, duplicates included.
    package fileprivate(set) var fields: [Field] = []

    fileprivate init() {}

    /// The well-formed fields called `name`, in order. Case doesn't matter.
    package func fields(named name: StaticString) -> [Field] { fields.filter { matches($0, name) } }

    /// The first well-formed field called `name`. Check ``fields(named:)`` where a second one
    /// would be suspicious, such as `From`.
    package func first(named name: StaticString) -> Field? { fields.first { matches($0, name) } }

    private func matches(_ field: Field, _ name: StaticString) -> Bool {
        !field.isMalformed && field.name.equalsCaseInsensitive(name, in: bytes)
    }

    /// Appends the unfolded value of `field`: without the CRLFs of folds, and without spaces and
    /// tabs at either end. Bare CR, bare LF and NUL are kept; the field says if there are any.
    package func appendValue(of field: Field, to output: inout ByteBuffer) {
        bytes.withSpan(of: field.rawValue) { raw in
            var start = 0
            var end = raw.count
            // CRLF occurs here only at folds, so it can be trimmed along with the white space.
            while start < end, isFoldingSpace(raw, start) { start += 1 }
            while end > start, isFoldingSpace(raw, end - 1) { end -= 1 }
            var runStart = start
            var index = start
            while index < end {
                if raw[index] == 0x0D, index + 1 < end, raw[index + 1] == 0x0A {
                    output.append(contentsOf: raw.extracting(runStart..<index))
                    index += 2
                    runStart = index
                } else {
                    index += 1
                }
            }
            output.append(contentsOf: raw.extracting(runStart..<end))
        }
    }

    /// The unfolded value of `field`, as text. For showing only: invalid UTF-8 is replaced.
    package func value(of field: Field) -> String {
        var output = ByteBuffer()
        appendValue(of: field, to: &output)
        return output.readableView.string(in: output)
    }

    private func isFoldingSpace(_ bytes: Span<UInt8>, _ index: Int) -> Bool {
        switch bytes[index] {
        case 0x20, 0x09: true
        case 0x0D: index + 1 < bytes.count && bytes[index + 1] == 0x0A
        case 0x0A: index > 0 && bytes[index - 1] == 0x0D
        default: false
        }
    }
}

/// Collects header lines into a ``HeaderBlock``.
///
/// Give it each line from a ``WireReader`` until ``add(_:from:)`` returns `true`.
package struct HeaderParser: Sendable {
    private let limits: HeaderLimits
    /// What has been read so far.
    package private(set) var header = HeaderBlock()

    package init(limits: HeaderLimits = HeaderLimits()) { self.limits = limits }

    /// Adds one line, whose bytes are in `buffer`. Returns `true` for the empty line that ends the
    /// header. A message may also end without one; ``header`` is then complete as it is.
    package mutating func add(_ line: WireReader.Line, from buffer: ByteBuffer) throws(HeaderError) -> Bool {
        if line.bytes.isEmpty { return true }
        guard header.bytes.readableBytes + line.bytes.length + 2 <= limits.bytes else {
            throw .tooManyBytes(limit: limits.bytes)
        }
        let isContinuation = buffer.withSpan(of: line.bytes) { $0[0] == 0x20 || $0[0] == 0x09 }

        if isContinuation, let last = header.fields.indices.last {
            guard header.fields[last].lineCount < limits.linesPerField else {
                throw .tooManyLinesInField(limit: limits.linesPerField)
            }
            let end = store(line, from: buffer)
            header.fields[last].rawValue.length = end - header.fields[last].rawValue.offset
            header.fields[last].lineCount += 1
            note(line, in: last)
            return false
        }

        guard header.fields.count < limits.fields else { throw .tooManyFields(limit: limits.fields) }
        let start = header.bytes.writerIndex
        let end = store(line, from: buffer)
        let whole = ByteView(offset: start, length: end - start)
        header.fields.append(isContinuation ? Self.malformed(whole) : Self.split(whole, in: header.bytes))
        note(line, in: header.fields.count - 1)
        return false
    }

    /// Copies the line and its CRLF, and returns the index after the line itself.
    private mutating func store(_ line: WireReader.Line, from buffer: ByteBuffer) -> Int {
        header.bytes.append(line.bytes, from: buffer)
        let end = header.bytes.writerIndex
        header.bytes.append("\r\n")
        return end
    }

    private mutating func note(_ line: WireReader.Line, in index: Int) {
        if line.hasNUL { header.fields[index].hasNUL = true }
        if line.hasBareCR { header.fields[index].hasBareCR = true }
        if line.hasBareLF { header.fields[index].hasBareLF = true }
    }

    private static func malformed(_ line: ByteView) -> HeaderBlock.Field {
        HeaderBlock.Field(name: ByteView(offset: line.offset, length: 0), rawValue: line, isMalformed: true)
    }

    private static func split(_ line: ByteView, in bytes: ByteBuffer) -> HeaderBlock.Field {
        bytes.withSpan(of: line) { span in
            var nameEnd = 0
            // RFC 5322 section 2.2: a name is printable US-ASCII without a colon.
            while nameEnd < span.count, span[nameEnd] > 0x20, span[nameEnd] < 0x7F, span[nameEnd] != 0x3A { nameEnd += 1 }
            var colon = nameEnd
            while colon < span.count, span[colon] == 0x20 || span[colon] == 0x09 { colon += 1 }
            guard nameEnd > 0, colon < span.count, span[colon] == 0x3A else { return malformed(line) }
            return HeaderBlock.Field(
                name: ByteView(offset: line.offset, length: nameEnd),
                rawValue: ByteView(offset: line.offset + colon + 1, length: span.count - colon - 1),
                hasSpaceBeforeColon: colon > nameEnd)
        }
    }
}
