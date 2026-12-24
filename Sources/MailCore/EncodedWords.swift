package import HTTPCore

/// Decodes header text with encoded words (RFC 2047), such as `=?UTF-8?Q?caf=C3=A9?=`.
///
/// For showing only. Parse a structured field such as `From` first and decode its parts
/// afterwards: decoded text may look like an address.
package enum EncodedWords {
    /// Character sets from the system that one value may use. Words after that stay as written.
    package static let maximumSystemCharsets = 32

    /// Decodes `value`, an unfolded header value or a part of one, and appends it to `output`.
    /// Returns `true` if a character set was unknown and its text is a guess.
    ///
    /// The result is valid UTF-8 without CR, LF or NUL: U+FFFD stands for those too. Other control
    /// characters are kept. Malformed encoded words stay as they were.
    ///
    /// More is accepted than RFC 2047 allows, because it is common: words longer than 75 bytes,
    /// words inside quotes or next to punctuation, empty text, and base64 without its padding.
    @discardableResult
    package static func decode(_ value: Span<UInt8>, into output: inout ByteBuffer) -> Bool {
        var text = ByteBuffer()
        let isGuessed = decodeWords(value, into: &text)
        text.withReadableSpan { appendWithoutLineBreaks($0, to: &output) }
        return isGuessed
    }

    private static func decodeWords(_ value: Span<UInt8>, into text: inout ByteBuffer) -> Bool {
        var isGuessed = false
        var systemCharsets = 0
        /// The last word's character set and converter, while nothing but white space follows it.
        /// Adjacent words share them, because a character may be split between words.
        var charset: Charset?
        var converter = CharsetConverter(from: .utf8)
        var content = ByteBuffer()
        /// Start of what is neither decoded nor copied yet.
        var pending = 0
        /// End of the white space at `pending`, as far as it was searched. Kept, because many words
        /// that stay as written can follow the same white space.
        var spaceEnd = 0
        var index = 0

        while index < value.count {
            content.clear()
            guard value[index] == 0x3D, let word = EncodedWord(in: value, at: index),
                  // Touching a word on the left is fine; `pending` is then where it ended.
                  (charset != nil && pending == index) || !isText(value, index - 1),
                  !isText(value, word.end),
                  word.appendContent(from: value, to: &content) else {
                index += 1
                continue
            }
            while spaceEnd < index, value[spaceEnd] == 0x20 || value[spaceEnd] == 0x09 { spaceEnd += 1 }
            let isAdjacent = charset != nil && spaceEnd == index
            if !isAdjacent || charset != word.charset {
                if case .other = word.charset {
                    guard systemCharsets < maximumSystemCharsets else {
                        index += 1
                        continue
                    }
                    systemCharsets += 1
                }
                converter.finish(into: &text)
                if !isAdjacent { appendPlain(value.extracting(pending..<index), to: &text) }
                converter = CharsetConverter(from: word.charset)
                charset = word.charset
                if converter.isGuessed { isGuessed = true }
            }
            content.withReadableSpan { converter.convert($0, into: &text) }
            index = word.end
            pending = index
            spaceEnd = index
        }
        converter.finish(into: &text)
        appendPlain(value.extracting(pending..<value.count), to: &text)
        return isGuessed
    }

    /// Text outside encoded words is US-ASCII, or UTF-8 by RFC 6532.
    private static func appendPlain(_ bytes: Span<UInt8>, to text: inout ByteBuffer) {
        var converter = CharsetConverter(from: .utf8)
        converter.convert(bytes, into: &text)
        converter.finish(into: &text)
    }

    private static func appendWithoutLineBreaks(_ text: Span<UInt8>, to output: inout ByteBuffer) {
        var start = 0
        for index in text.indices where text[index] == 0x0D || text[index] == 0x0A || text[index] == 0 {
            output.append(contentsOf: text.extracting(start..<index))
            output.append("\u{FFFD}")
            start = index + 1
        }
        output.append(contentsOf: text.extracting(start..<text.count))
    }

    /// Whether a letter, digit or non-ASCII byte is at `index`. An encoded word can't touch one.
    private static func isText(_ value: Span<UInt8>, _ index: Int) -> Bool {
        guard index >= 0, index < value.count else { return false }
        return switch value[index] {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x80...0xFF: true
        default: false
        }
    }
}

extension HeaderBlock {
    /// The unfolded value of `field` with its encoded words decoded, for showing. Only for fields
    /// that are plain text, such as `Subject`; see ``EncodedWords``.
    package func decodedText(of field: Field) -> String {
        var value = ByteBuffer()
        appendValue(of: field, to: &value)
        var text = ByteBuffer()
        value.withReadableSpan { _ = EncodedWords.decode($0, into: &text) }
        return text.readableView.string(in: text)
    }
}

/// The parts of `=?charset?encoding?text?=`.
private struct EncodedWord {
    var charset: Charset
    var isBase64: Bool
    var text: Range<Int>
    /// Index after the closing `?=`.
    var end: Int

    /// Returns `nil` if there is no encoded word at `start`. It never looks past the fourth `?`,
    /// so searching a long value for words takes linear time.
    init?(in value: Span<UInt8>, at start: Int) {
        func byte(_ index: Int) -> UInt8? { index < value.count ? value[index] : nil }
        guard byte(start) == 0x3D, byte(start + 1) == 0x3F else { return nil }

        let nameStart = start + 2
        var nameEnd = nameStart
        while let next = byte(nameEnd), next != 0x3F {
            guard next > 0x20, next < 0x7F else { return nil }
            nameEnd += 1
        }
        // RFC 2231 section 5: a language may follow the character set, after `*`.
        let name = value.extracting(nameStart..<nameEnd)
        let nameLength = ASCII.firstIndex(of: 0x2A, in: name) ?? name.count
        guard nameLength > 0 else { return nil }

        switch byte(nameEnd + 1) {
        case 0x42, 0x62: isBase64 = true
        case 0x51, 0x71: isBase64 = false
        default: return nil
        }
        guard byte(nameEnd + 2) == 0x3F else { return nil }

        let textStart = nameEnd + 3
        var textEnd = textStart
        while let next = byte(textEnd), next != 0x3F {
            guard next > 0x20, next < 0x7F else { return nil }
            textEnd += 1
        }
        guard byte(textEnd + 1) == 0x3D else { return nil }
        charset = Charset(name: name.extracting(first: nameLength))
        text = textStart..<textEnd
        end = textEnd + 2
    }

    /// Appends the bytes that the word stands for, still in its character set. Returns `false` if
    /// the text doesn't follow its encoding; what was appended is then useless.
    func appendContent(from value: Span<UInt8>, to content: inout ByteBuffer) -> Bool {
        let text = value.extracting(text)
        return isBase64 ? Self.decodeBase64(text, into: &content) : Self.decodeQ(text, into: &content)
    }

    private static func decodeBase64(_ text: Span<UInt8>, into content: inout ByteBuffer) -> Bool {
        var characters = text.count
        while characters > 0, text[characters - 1] == 0x3D { characters -= 1 }
        // One character alone has too few bits for a byte.
        guard characters % 4 != 1 else { return false }
        var decoder = TransferDecoder(.base64)
        decoder.decode(text, into: &content)
        // Checked before the end, where missing padding would count as damage.
        guard !decoder.isDamaged else { return false }
        decoder.finish(into: &content)
        return true
    }

    /// RFC 2047 section 4.2: quoted-printable, with `_` for a space.
    private static func decodeQ(_ text: Span<UInt8>, into content: inout ByteBuffer) -> Bool {
        var index = 0
        while index < text.count {
            switch text[index] {
            case 0x5F:
                content.append(0x20)
            case 0x3D:
                guard index + 2 < text.count, let high = ASCII.hexDigitValue(text[index + 1]),
                      let low = ASCII.hexDigitValue(text[index + 2]) else { return false }
                content.append(high << 4 | low)
                index += 2
            default:
                content.append(text[index])
            }
            index += 1
        }
        return true
    }
}
