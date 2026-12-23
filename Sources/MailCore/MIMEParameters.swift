package import HTTPCore

/// One parameter of a MIME header field, such as `charset=utf-8`.
package struct MIMEParameter: Sendable, Equatable {
    /// The name in lower case, without the `*` and numbers of RFC 2231.
    package let name: ByteView
    /// The value's bytes: sections joined, quoting and percent encoding removed, but not converted
    /// from ``charset``. They can hold anything, including NUL and line ends.
    package let value: ByteView
    /// The character set an extended value named, as written.
    package let charset: ByteView?
    /// The language an extended value named, as written.
    package let language: ByteView?
}

/// The parameters of a `Content-Type` or `Content-Disposition` field (RFC 2045 and RFC 2231).
///
/// Damaged input never stops the parser: it keeps what it can read and sets ``isDoubtful``. Where
/// software is known to disagree, these are the choices made:
///
/// - Of a repeated parameter, or a repeated section of one, the first counts.
/// - Of the forms of one parameter, `name*=` counts before `name*0=`, and that before `name=`.
/// - Sections are joined in the order of their numbers, up to the first number missing.
/// - An unquoted value with characters that need quotes runs to the next semicolon.
package struct MIMEParameters: Sendable {
    /// Most parameters read from one field, counting every section of a continued one. The rest
    /// are ignored.
    package static let limit = 100
    /// Longest parameter name read, in bytes. Longer ones are ignored.
    package static let nameLimit = 64

    /// What the views in ``all`` point into.
    package private(set) var bytes = ByteBuffer()
    /// The parameters in the order they first appeared, each name once.
    package private(set) var all: [MIMEParameter] = []
    /// The field is malformed or repeats something, so other software may read it differently.
    package private(set) var isDoubtful = false

    /// The parameter called `name`. Case doesn't matter.
    package func first(named name: StaticString) -> MIMEParameter? {
        all.first { $0.name.equalsCaseInsensitive(name, in: bytes) }
    }

    /// The value of `parameter` as text. For showing only: undecodable bytes are replaced, and it
    /// can contain control characters and direction marks.
    package func text(of parameter: MIMEParameter) -> String {
        // #0018 plugs in here, and only here:
        // - convert `value` from `charset` with its converter, which knows more character sets;
        // - when `charset` is nil, decode encoded words. RFC 2047 forbids them in parameters, but
        //   they are common in file names.
        // ``AttachmentName`` cleans the result, so it must stay the last step.
        Self.convert(parameter.value, from: parameter.charset, in: bytes)
    }

    /// Knows ISO-8859-1 and UTF-8, which includes US-ASCII. Anything else is read as UTF-8.
    private static func convert(_ value: ByteView, from charset: ByteView?, in bytes: ByteBuffer) -> String {
        guard let charset, charset.equalsCaseInsensitive("iso-8859-1", in: bytes) else { return value.string(in: bytes) }
        var output = ByteBuffer()
        bytes.withSpan(of: value) { span in
            for index in span.indices {
                let byte = span[index]
                if byte < 0x80 {
                    output.append(byte)
                } else {
                    output.append(0xC0 | byte >> 6)
                    output.append(0x80 | byte & 0x3F)
                }
            }
        }
        return output.readableView.string(in: output)
    }

    // MARK: Parsing

    /// A parameter as found in the field, with ranges of the field's bytes.
    private struct Item {
        var name: Range<Int>
        /// The number of a continued parameter's section.
        var section: Int?
        /// Percent-encoded.
        var isExtended = false
        var value: MIMEScanner.Value
    }

    init() {}

    /// Reads the parameters from the scanner's position to the end of `field`.
    init(_ field: Span<UInt8>, scanner: inout MIMEScanner) {
        let items = Self.items(in: field, scanner: &scanner)
        isDoubtful = scanner.isDoubtful
        // At most `limit` short names, so comparing all pairs is cheap.
        var isUsed = [Bool](repeating: false, count: items.count)
        for index in items.indices where !isUsed[index] {
            var same: [Item] = []
            for other in index..<items.count where !isUsed[other] {
                guard Self.areEqual(items[index].name, items[other].name, in: field) else { continue }
                isUsed[other] = true
                same.append(items[other])
            }
            add(same, from: field)
        }
    }

    mutating func markDoubtful() { isDoubtful = true }

    /// Appends a copy of `range` of `field` in lower case.
    mutating func storeLowercased(_ range: Range<Int>, of field: Span<UInt8>) -> ByteView {
        let start = bytes.writerIndex
        for index in range { bytes.append(MIMEScanner.lowercased(field[index])) }
        return view(from: start)
    }

    private func view(from start: Int) -> ByteView { ByteView(offset: start, length: bytes.writerIndex - start) }

    private static func items(in field: Span<UInt8>, scanner: inout MIMEScanner) -> [Item] {
        var items: [Item] = []
        var hasSeparator = false
        while true {
            scanner.skipSpace(in: field)
            guard scanner.position < field.count else { return items }
            if field[scanner.position] == 0x3B {
                scanner.position += 1
                hasSeparator = true
                continue
            }
            guard items.count < limit else {
                scanner.isDoubtful = true
                return items
            }
            if !hasSeparator { scanner.isDoubtful = true }
            hasSeparator = false
            let name = scanner.token(in: field)
            scanner.skipSpace(in: field)
            guard !name.isEmpty, scanner.position < field.count, field[scanner.position] == 0x3D else {
                scanner.isDoubtful = true
                scanner.skipToSemicolon(in: field)
                continue
            }
            scanner.position += 1
            scanner.skipSpace(in: field)
            let value = scanner.value(in: field)
            if let item = item(name: name, value: value, in: field) {
                items.append(item)
            } else {
                scanner.isDoubtful = true
            }
        }
    }

    /// Splits `name*2*` into its parts, or returns `nil` if they make no sense.
    private static func item(name: Range<Int>, value: MIMEScanner.Value, in field: Span<UInt8>) -> Item? {
        var end = name.lowerBound
        while end < name.upperBound, field[end] != 0x2A { end += 1 }
        guard end > name.lowerBound, end - name.lowerBound <= nameLimit else { return nil }
        var item = Item(name: name.lowerBound..<end, value: value)
        guard end < name.upperBound else { return item }

        var index = end + 1
        if index == name.upperBound {
            item.isExtended = true
            return item
        }
        let digits = index
        var number = 0
        while index < name.upperBound, index - digits < 4, field[index] >= 0x30, field[index] <= 0x39 {
            number = number * 10 + Int(field[index] - 0x30)
            index += 1
        }
        // RFC 2231 section 3: no leading zeros.
        guard index > digits, index == digits + 1 || field[digits] != 0x30 else { return nil }
        item.section = number
        if index < name.upperBound, field[index] == 0x2A {
            item.isExtended = true
            index += 1
        }
        return index == name.upperBound ? item : nil
    }

    private static func areEqual(_ first: Range<Int>, _ second: Range<Int>, in field: Span<UInt8>) -> Bool {
        guard first.count == second.count else { return false }
        for offset in 0..<first.count
        where MIMEScanner.lowercased(field[first.lowerBound + offset]) != MIMEScanner.lowercased(field[second.lowerBound + offset]) {
            return false
        }
        return true
    }

    /// Adds the one parameter that `items`, which all have its name, amount to.
    private mutating func add(_ items: [Item], from field: Span<UInt8>) {
        var plain: Item?
        var extended: Item?
        var sections: [Int: Item] = [:]
        for item in items {
            if let section = item.section {
                if sections[section] == nil { sections[section] = item } else { isDoubtful = true }
            } else if item.isExtended {
                if extended == nil { extended = item } else { isDoubtful = true }
            } else {
                if plain == nil { plain = item } else { isDoubtful = true }
            }
        }
        var joined: [Item] = []
        while let next = sections[joined.count] { joined.append(next) }
        if joined.count < sections.count { isDoubtful = true }
        if (plain == nil ? 0 : 1) + (extended == nil ? 0 : 1) + (sections.isEmpty ? 0 : 1) > 1 { isDoubtful = true }

        let chosen = extended.map { [$0] } ?? (joined.isEmpty ? plain.map { [$0] } ?? [] : joined)
        guard let first = chosen.first else { return }
        let name = storeLowercased(first.name, of: field)
        var charset: ByteView?
        var language: ByteView?
        var firstRange = first.value.range
        if first.isExtended {
            if let quotes = Self.quotes(in: firstRange, of: field) {
                charset = store(firstRange.lowerBound..<quotes.0, of: field)
                language = store(quotes.0 + 1..<quotes.1, of: field)
                firstRange = quotes.1 + 1..<firstRange.upperBound
            } else {
                isDoubtful = true
            }
        }
        let start = bytes.writerIndex
        for (index, item) in chosen.enumerated() {
            // Extended values can't be quoted, and need the character set the first section names.
            if item.isExtended, item.value.isQuoted || !first.isExtended { isDoubtful = true }
            appendValue(item, range: index == 0 ? firstRange : item.value.range, of: field)
        }
        all.append(MIMEParameter(name: name, value: view(from: start), charset: charset, language: language))
    }

    /// Where the two `'` of `charset'language'text` are.
    private static func quotes(in range: Range<Int>, of field: Span<UInt8>) -> (Int, Int)? {
        var first: Int?
        for index in range where field[index] == 0x27 {
            if let first { return (first, index) }
            first = index
        }
        return nil
    }

    private mutating func store(_ range: Range<Int>, of field: Span<UInt8>) -> ByteView? {
        guard !range.isEmpty else { return nil }
        let start = bytes.writerIndex
        bytes.append(contentsOf: field.extracting(range))
        return view(from: start)
    }

    /// Appends a value without folds, backslashes and percent encoding.
    private mutating func appendValue(_ item: Item, range: Range<Int>, of field: Span<UInt8>) {
        var index = range.lowerBound
        let end = range.upperBound
        while index < end {
            let byte = field[index]
            if byte == 0x0D, index + 1 < end, field[index + 1] == 0x0A {
                index += 2
            } else if byte == 0x5C, item.value.isQuoted, index + 1 < end {
                bytes.append(field[index + 1])
                index += 2
            } else if byte == 0x25, item.isExtended {
                if index + 2 < end, let high = MIMEScanner.hexValue(field[index + 1]), let low = MIMEScanner.hexValue(field[index + 2]) {
                    bytes.append(high << 4 | low)
                    index += 3
                } else {
                    isDoubtful = true
                    bytes.append(byte)
                    index += 1
                }
            } else {
                bytes.append(byte)
                index += 1
            }
        }
    }
}

/// Reads the pieces of a structured MIME field. Every step moves forward, so the work is
/// proportional to the field's length.
struct MIMEScanner {
    struct Value {
        /// The value in the field, without its quotes but with its backslashes and folds.
        var range: Range<Int>
        var isQuoted: Bool
    }

    var position = 0
    var isDoubtful = false

    /// Skips white space, folds and comments.
    mutating func skipSpace(in field: Span<UInt8>) {
        while position < field.count {
            if field[position] == 0x28 {
                skipComment(in: field)
            } else if Self.isSpace(field[position]) {
                position += 1
            } else {
                return
            }
        }
    }

    /// Skips a comment, which can contain others. One that never ends takes the rest of the field.
    private mutating func skipComment(in field: Span<UInt8>) {
        var depth = 0
        while position < field.count {
            let byte = field[position]
            position += 1
            switch byte {
            case 0x28: depth += 1
            case 0x29:
                depth -= 1
                if depth == 0 { return }
            case 0x5C: position = min(position + 1, field.count)
            default: break
            }
        }
        isDoubtful = true
    }

    /// Reads a token, which is empty if there is none here.
    mutating func token(in field: Span<UInt8>) -> Range<Int> {
        let start = position
        while position < field.count, Self.isTokenByte(field[position]) { position += 1 }
        return start..<position
    }

    mutating func skipToSemicolon(in field: Span<UInt8>) {
        while position < field.count, field[position] != 0x3B { position += 1 }
    }

    /// Reads a parameter's value, quoted or not.
    mutating func value(in field: Span<UInt8>) -> Value {
        if position < field.count, field[position] == 0x22 {
            position += 1
            let start = position
            while position < field.count {
                if field[position] == 0x22 {
                    position += 1
                    return Value(range: start..<position - 1, isQuoted: true)
                }
                position = min(position + (field[position] == 0x5C ? 2 : 1), field.count)
            }
            isDoubtful = true   // the closing quote is missing
            return Value(range: start..<position, isQuoted: true)
        }

        var range = token(in: field)
        skipSpace(in: field)
        if position < field.count, field[position] != 0x3B {
            // Needs quotes but has none, such as `my file.txt` or `=_boundary`.
            isDoubtful = true
            skipToSemicolon(in: field)
            var end = position
            while end > range.lowerBound, Self.isSpace(field[end - 1]) { end -= 1 }
            range = range.lowerBound..<end
        } else if range.isEmpty {
            isDoubtful = true
        }
        return Value(range: range, isQuoted: false)
    }

    /// Counts CR and LF, which are folds here; ``HeaderBlock/Field`` reports any that aren't.
    private static func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 || byte == 0x0D || byte == 0x0A }

    /// RFC 2045 section 5.1, and bytes over 0x7F because raw UTF-8 is common (RFC 6532).
    private static func isTokenByte(_ byte: UInt8) -> Bool {
        switch byte {
        case 0...0x20, 0x7F: false
        case 0x28, 0x29, 0x3C, 0x3E, 0x40, 0x2C, 0x3B, 0x3A, 0x5C, 0x22, 0x2F, 0x5B, 0x5D, 0x3F, 0x3D: false   // ()<>@,;:\"/[]?=
        default: true
        }
    }

    static func lowercased(_ byte: UInt8) -> UInt8 { byte >= 0x41 && byte <= 0x5A ? byte | 0x20 : byte }

    static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: byte - 0x30
        case 0x41...0x46: byte - 0x41 + 10
        case 0x61...0x66: byte - 0x61 + 10
        default: nil
        }
    }
}
