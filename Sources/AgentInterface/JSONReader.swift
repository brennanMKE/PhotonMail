/// One value of a JSON text, and where it starts.
package struct JSONValue: Sendable, Equatable {
    package enum Content: Sendable, Equatable {
        case object([Member])
        case array([JSONValue])
        /// Decoded, and valid UTF-8.
        case string([UInt8])
        case integer(Int)
        case boolean(Bool)
        case null
    }

    package struct Member: Sendable, Equatable {
        /// Decoded, and valid UTF-8. Never twice in one object.
        package let key: [UInt8]
        package let keyOffset: Int
        package let value: JSONValue
    }

    package let content: Content
    /// Bytes before the value.
    package let offset: Int
}

/// One step from an object or a list to a value in it.
package enum JSONStep: Sendable, Equatable {
    case key([UInt8])
    case index(Int)
}

/// Reads JSON (RFC 8259) and refuses whatever two programs might read differently: repeated keys,
/// numbers that aren't plain integers, lone surrogates and bytes that aren't UTF-8.
package struct JSONReader {
    package struct Limits: Sendable {
        /// Longest text in bytes.
        package var size: Int
        /// Objects and lists inside each other.
        package var depth: Int
        /// Values in the whole text, with objects and lists.
        package var values: Int

        package init(size: Int = 1024 * 1024, depth: Int = 16, values: Int = 100_000) {
            (self.size, self.depth, self.values) = (size, depth, values)
        }
    }

    package enum Problem: Error, Sendable, Equatable {
        package enum Expected: Sendable { case value, key, colon, commaOrEnd, end }

        case tooLarge(limit: Int)
        case tooDeep(limit: Int)
        case tooManyValues(limit: Int)
        case endsTooEarly
        case expected(Expected)
        case byteOrderMark
        case notUTF8
        case controlCharacterInString
        case unknownEscape
        case loneSurrogate
        /// It has a fraction, an exponent, a leading zero or no digits, or is minus zero.
        case notAPlainInteger
        case integerTooLarge
        case repeatedKey
    }

    package struct Failure: Error, Sendable, Equatable {
        package let problem: Problem
        /// Bytes before the place.
        package let offset: Int
        package let path: [JSONStep]
    }

    private let limits: Limits
    private var position = 0
    private var valueCount = 0
    private var depth = 0
    private var path: [JSONStep] = []
    private var repeatedKeys: [Failure] = []

    /// Reads the whole text. The first mistake ends it, except that repeated keys are all returned:
    /// **with any of those, the value must not be used.** It then has the first of them.
    package static func read(
        _ bytes: Span<UInt8>, limits: Limits = Limits()
    ) throws(Failure) -> (value: JSONValue, repeatedKeys: [Failure]) {
        var reader = JSONReader(limits: limits)
        guard bytes.count <= limits.size else { throw reader.failure(.tooLarge(limit: limits.size)) }
        if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF { throw reader.failure(.byteOrderMark) }
        let value = try reader.value(bytes)
        reader.skipSpace(bytes)
        guard reader.position == bytes.count else { throw reader.failure(.expected(.end)) }
        return (value, reader.repeatedKeys)
    }

    private init(limits: Limits) { self.limits = limits }

    private func failure(_ problem: Problem, at offset: Int? = nil) -> Failure {
        Failure(problem: problem, offset: offset ?? position, path: path)
    }

    // MARK: Values

    private mutating func value(_ bytes: Span<UInt8>) throws(Failure) -> JSONValue {
        skipSpace(bytes)
        valueCount += 1
        guard valueCount <= limits.values else { throw failure(.tooManyValues(limit: limits.values)) }
        let start = position
        let content: JSONValue.Content
        switch try next(bytes) {
        case 0x7B: content = .object(try members(bytes))
        case 0x5B: content = .array(try elements(bytes))
        case 0x22: content = .string(try string(bytes))
        case 0x2D, 0x30...0x39: content = .integer(try integer(bytes))
        case 0x74: content = try word("true", .boolean(true), bytes)
        case 0x66: content = try word("false", .boolean(false), bytes)
        case 0x6E: content = try word("null", .null, bytes)
        default: throw failure(.expected(.value))
        }
        return JSONValue(content: content, offset: start)
    }

    private mutating func members(_ bytes: Span<UInt8>) throws(Failure) -> [JSONValue.Member] {
        var members: [JSONValue.Member] = []
        var keys: Set<[UInt8]> = []
        try enter()
        if try take(0x7D, bytes) { return members }
        while true {
            skipSpace(bytes)
            let start = position
            guard try next(bytes) == 0x22 else { throw failure(.expected(.key)) }
            let key = try string(bytes)
            path.append(.key(key))
            guard try take(0x3A, bytes) else { throw failure(.expected(.colon)) }
            let isNew = keys.insert(key).inserted
            if !isNew { repeatedKeys.append(failure(.repeatedKey, at: start)) }
            let value = try value(bytes)
            if isNew { members.append(.init(key: key, keyOffset: start, value: value)) }
            path.removeLast()
            if try take(0x2C, bytes) { continue }
            guard try take(0x7D, bytes) else { throw failure(.expected(.commaOrEnd)) }
            return members
        }
    }

    private mutating func elements(_ bytes: Span<UInt8>) throws(Failure) -> [JSONValue] {
        var elements: [JSONValue] = []
        try enter()
        if try take(0x5D, bytes) { return elements }
        while true {
            path.append(.index(elements.count))
            elements.append(try value(bytes))
            path.removeLast()
            if try take(0x2C, bytes) { continue }
            guard try take(0x5D, bytes) else { throw failure(.expected(.commaOrEnd)) }
            return elements
        }
    }

    /// Goes past the `{` or `[`.
    private mutating func enter() throws(Failure) {
        depth += 1
        guard depth <= limits.depth else { throw failure(.tooDeep(limit: limits.depth)) }
        position += 1
    }

    private mutating func word(
        _ word: StaticString, _ content: JSONValue.Content, _ bytes: Span<UInt8>
    ) throws(Failure) -> JSONValue.Content {
        let start = position
        for byte in word.description.utf8 {
            guard position < bytes.count, bytes[position] == byte else { throw failure(.expected(.value), at: start) }
            position += 1
        }
        return content
    }

    private mutating func integer(_ bytes: Span<UInt8>) throws(Failure) -> Int {
        let start = position
        let isNegative = bytes[position] == 0x2D
        if isNegative { position += 1 }
        let firstDigit = position
        var number = 0
        var fits = true
        while position < bytes.count, (0x30...0x39).contains(bytes[position]) {
            // Counted down, because the smallest number has no positive counterpart.
            let (product, isTooLarge) = number.multipliedReportingOverflow(by: 10)
            let (sum, isTooLargeToo) = product.subtractingReportingOverflow(Int(bytes[position] - 0x30))
            if isTooLarge || isTooLargeToo { fits = false }
            number = fits ? sum : 0
            position += 1
        }
        let digits = position - firstDigit
        let isPlain = digits > 0 && (bytes[firstDigit] != 0x30 || (digits == 1 && !isNegative))
        if position < bytes.count, bytes[position] == 0x2E || bytes[position] | 0x20 == 0x65 {
            throw failure(.notAPlainInteger, at: start)
        }
        guard isPlain else { throw failure(.notAPlainInteger, at: start) }
        guard fits, isNegative || number != .min else { throw failure(.integerTooLarge, at: start) }
        return isNegative ? number : -number
    }

    // MARK: Strings

    private mutating func string(_ bytes: Span<UInt8>) throws(Failure) -> [UInt8] {
        position += 1
        var text: [UInt8] = []
        while true {
            let byte = try next(bytes)
            switch byte {
            case 0x22:
                position += 1
                return text
            case 0x5C:
                text += UTF8.encode(try escaped(bytes))!
            case 0..<0x20:
                throw failure(.controlCharacterInString)
            case 0..<0x80:
                text.append(byte)
                position += 1
            default:
                let length = Self.lengthOfCharacter(at: position, in: bytes)
                guard length > 0 else { throw failure(.notUTF8) }
                for _ in 0..<length {
                    text.append(bytes[position])
                    position += 1
                }
            }
        }
    }

    private mutating func escaped(_ bytes: Span<UInt8>) throws(Failure) -> Unicode.Scalar {
        let start = position
        position += 1
        let letter = try next(bytes)
        position += 1
        switch letter {
        case 0x22, 0x5C, 0x2F: return Unicode.Scalar(letter)
        case 0x62: return "\u{08}"
        case 0x66: return "\u{0C}"
        case 0x6E: return "\n"
        case 0x72: return "\r"
        case 0x74: return "\t"
        case 0x75: break
        default: throw failure(.unknownEscape, at: start)
        }
        let unit = try hexadecimal(bytes, escapeAt: start)
        if let scalar = Unicode.Scalar(unit) { return scalar }
        guard unit < 0xDC00, bytes.count - position >= 2, bytes[position] == 0x5C, bytes[position + 1] == 0x75 else {
            throw failure(.loneSurrogate, at: start)
        }
        position += 2
        let low = try hexadecimal(bytes, escapeAt: position - 2)
        guard (0xDC00...0xDFFF).contains(low), let scalar = Unicode.Scalar(0x10000 + (unit - 0xD800) << 10 + (low - 0xDC00))
        else { throw failure(.loneSurrogate, at: start) }
        return scalar
    }

    private mutating func hexadecimal(_ bytes: Span<UInt8>, escapeAt start: Int) throws(Failure) -> UInt32 {
        var number: UInt32 = 0
        for _ in 0..<4 {
            let byte = try next(bytes)
            let digit: UInt8
            switch byte {
            case 0x30...0x39: digit = byte - 0x30
            case 0x41...0x46, 0x61...0x66: digit = byte | 0x20 - 0x57
            default: throw failure(.unknownEscape, at: start)
            }
            number = number << 4 | UInt32(digit)
            position += 1
        }
        return number
    }

    /// The bytes of the character that starts with a byte above ASCII, or 0 if it isn't valid UTF-8
    /// (Unicode, table 3-7).
    private static func lengthOfCharacter(at start: Int, in bytes: Span<UInt8>) -> Int {
        let length: Int
        var second: ClosedRange<UInt8> = 0x80...0xBF
        switch bytes[start] {
        case 0xC2...0xDF: length = 2
        case 0xE0: (length, second) = (3, 0xA0...0xBF)
        case 0xED: (length, second) = (3, 0x80...0x9F)
        case 0xE1...0xEF: length = 3
        case 0xF0: (length, second) = (4, 0x90...0xBF)
        case 0xF1...0xF3: length = 4
        case 0xF4: (length, second) = (4, 0x80...0x8F)
        default: return 0
        }
        guard bytes.count - start >= length, second.contains(bytes[start + 1]) else { return 0 }
        for index in start + 2..<start + length where !(0x80...0xBF).contains(bytes[index]) { return 0 }
        return length
    }

    // MARK: Bytes

    private func next(_ bytes: Span<UInt8>) throws(Failure) -> UInt8 {
        guard position < bytes.count else { throw failure(.endsTooEarly) }
        return bytes[position]
    }

    /// Skips space and then `byte`, if it is there. A closing one ends the object or list.
    private mutating func take(_ byte: UInt8, _ bytes: Span<UInt8>) throws(Failure) -> Bool {
        skipSpace(bytes)
        guard try next(bytes) == byte else { return false }
        position += 1
        if byte == 0x7D || byte == 0x5D { depth -= 1 }
        return true
    }

    private mutating func skipSpace(_ bytes: Span<UInt8>) {
        while position < bytes.count {
            switch bytes[position] {
            case 0x20, 0x09, 0x0A, 0x0D: position += 1
            default: return
            }
        }
    }
}
