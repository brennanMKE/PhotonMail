/// Text from outside, made safe to show to the owner. Also a valid JSON string.
package enum QuotedText {
    /// `text` in quotes. Everything that can't be seen, or that changes how the text around it is
    /// shown, is written as `\uXXXX`.
    package static func quoted(_ text: String) -> String {
        var bytes: [UInt8] = []
        append(text, to: &bytes)
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Adds what ``quoted(_:)`` returns.
    static func append(_ text: String, to bytes: inout [UInt8]) {
        bytes.append(0x22)
        // A combining mark changes the character before it, which must not be a quote or an escape.
        var canCombine = false
        for scalar in text.unicodeScalars {
            if scalar == "\"" || scalar == "\\" {
                bytes.append(0x5C)
                bytes.append(UInt8(scalar.value))
                canCombine = false
            } else if mustEscape(scalar, canCombine: canCombine) {
                for unit in UTF16.encode(scalar)! { escape(unit, to: &bytes) }
                canCombine = false
            } else {
                bytes += UTF8.encode(scalar)!
                canCombine = true
            }
        }
        bytes.append(0x22)
    }

    private static func escape(_ unit: UInt16, to bytes: inout [UInt8]) {
        let digits: StaticString = "0123456789abcdef"
        bytes += [0x5C, 0x75]
        digits.withUTF8Buffer { digits in
            for shift in stride(from: 12, through: 0, by: -4) { bytes.append(digits[Int(unit >> UInt16(shift)) & 15]) }
        }
    }

    /// Whether `scalar` can't be seen, or changes how the text around it is shown.
    ///
    /// - Parameter canCombine: whether a mark may change the character before it.
    package static func mustEscape(_ scalar: Unicode.Scalar, canCombine: Bool) -> Bool {
        if scalar.isASCII { return scalar.value < 0x20 || scalar.value == 0x7F }
        // The empty Braille pattern is blank. U+FFFD stands for bytes that aren't UTF-8.
        if scalar == "\u{2800}" || scalar == "\u{FFFD}" { return true }
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .spaceSeparator, .surrogate, .privateUse, .unassigned:
            return true
        case .nonspacingMark, .enclosingMark, .spacingMark:
            return !canCombine || scalar.properties.isDefaultIgnorableCodePoint
        default:
            return scalar.properties.isDefaultIgnorableCodePoint
        }
    }
}
