import AccessLog
import HTTPCore
import MailCore

extension AuditRecord {
    /// Longest line, in bytes, with its line end.
    package static let lineLimit = 64 * 1024

    /// The record as one line of JSON. The fields always have this order:
    ///
    ///     {"time":"2026-12-23T16:28:00Z","agent":"support","account":"work","action":"read",
    ///      "folder":"INBOX","uidValidity":7,"uid":42,"result":"refused","reason":"tooOld"}
    ///
    /// Sending adds `recipients` and `recipientCount`. If a refused send has more recipients than
    /// fit, the first ones are listed and the count is still right. Any other send that long is an
    /// error, because its record would hide where mail went.
    func line() throws(AuditLogError) -> [UInt8] {
        var line = LineWriter()
        line.raw("{\"time\":\"")
        line.time(time)
        line.raw("\",\"agent\":")
        line.string(agent.text)
        line.raw(",\"account\":")
        line.string(account.text)
        line.raw(",\"action\":")
        line.string(action.name)

        var folder: FolderName?
        var numbers: (validity: UInt32, uid: UInt32)?
        switch subject {
        case .account: break
        case .folder(let name): folder = name
        case .message(let name, let uidValidity, let uid): (folder, numbers) = (name, (uidValidity, uid))
        }
        line.raw(",\"folder\":")
        if let folder { line.string(folder.text) } else { line.raw("null") }
        line.raw(",\"uidValidity\":")
        line.raw(numbers.map { String($0.validity) } ?? "null")
        line.raw(",\"uid\":")
        line.raw(numbers.map { String($0.uid) } ?? "null")

        let (name, reason, isRefused): (String, Reason?, Bool) = switch result {
        case .allowed: ("allowed", nil, false)
        case .refused(let reason): ("refused", reason, true)
        case .done: ("done", nil, false)
        case .failed(let reason): ("failed", reason, false)
        case .unknown: ("unknown", nil, false)
        }
        line.raw(",\"result\":")
        line.string(name)
        line.raw(",\"reason\":")
        if let reason { line.string(reason.code) } else { line.raw("null") }

        if case .send(let recipients) = action {
            line.raw(",\"recipients\":[")
            // Room for the end of the line.
            let limit = Self.lineLimit - 64
            for (index, recipient) in recipients.enumerated() {
                let length = line.bytes.count
                if index > 0 { line.raw(",") }
                line.string(recipient.description)
                if line.bytes.count > limit {
                    guard isRefused else { throw .tooLong(limit: Self.lineLimit) }
                    line.bytes.removeSubrange(length...)
                    break
                }
            }
            line.raw("],\"recipientCount\":\(recipients.count)")
        }
        line.raw("}\n")
        return line.bytes
    }
}

private struct LineWriter {
    var bytes: [UInt8] = []

    /// Only for text of our own.
    mutating func raw(_ text: String) { bytes += text.utf8 }

    mutating func time(_ seconds: Int64) {
        var date = ByteBuffer()
        date.withWriter(reservingCapacity: AccessLogLineFormatter.dateLength(.json)) {
            AccessLogLineFormatter.writeDate(seconds, format: .json, to: &$0)
        }
        date.withReadableSpan { span in for index in span.indices { bytes.append(span[index]) } }
    }

    /// Adds a JSON string. Everything that can't be seen, or that changes how the text around it is
    /// shown, is written as `\uXXXX`.
    mutating func string(_ text: String) {
        bytes.append(0x22)
        // A combining mark changes the character before it, which must not be a quote or an escape.
        var canCombine = false
        for scalar in text.unicodeScalars {
            if scalar == "\"" || scalar == "\\" {
                bytes.append(0x5C)
                bytes.append(UInt8(scalar.value))
                canCombine = false
            } else if Self.mustEscape(scalar, canCombine: canCombine) {
                for unit in UTF16.encode(scalar)! { escape(unit) }
                canCombine = false
            } else {
                bytes += UTF8.encode(scalar)!
                canCombine = true
            }
        }
        bytes.append(0x22)
    }

    private mutating func escape(_ unit: UInt16) {
        let digits: StaticString = "0123456789abcdef"
        raw("\\u")
        digits.withUTF8Buffer { digits in
            for shift in stride(from: 12, through: 0, by: -4) { bytes.append(digits[Int(unit >> UInt16(shift)) & 15]) }
        }
    }

    private static func mustEscape(_ scalar: Unicode.Scalar, canCombine: Bool) -> Bool {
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
