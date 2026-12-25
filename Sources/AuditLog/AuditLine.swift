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
    /// A move adds `destination`. The actions about a message to send, from `submit` to `send`, add
    /// `recipients` and `recipientCount`, and `digest` if there is one. What a person did ends with `person`, `issuer`
    /// and `subject`. If a refused one has more recipients
    /// than fit, the first ones are listed and the count is still right. Any other that long is an error,
    /// because its record would hide where mail went.
    func line() throws(AuditLogError) -> [UInt8] {
        var line = LineWriter()
        line.raw("{\"time\":\"")
        line.time(time)
        line.raw("\",\"agent\":")
        if let agent { line.string(agent.text) } else { line.raw("null") }
        line.raw(",\"account\":")
        if let account { line.string(account.text) } else { line.raw("null") }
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

        if case .move(let destination) = action {
            line.raw(",\"destination\":")
            line.string(destination.text)
        }
        var end = LineWriter()
        if let person {
            end.raw(",\"person\":")
            if let name = person.name { end.string(name) } else { end.raw("null") }
            end.raw(",\"issuer\":")
            end.string(person.issuer)
            end.raw(",\"subject\":")
            end.string(person.subject)
        }
        if let recipients = action.recipients {
            line.raw(",\"recipients\":[")
            // Room for the end of the line.
            let limit = Self.lineLimit - 160 - end.bytes.count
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
            if let digest { line.raw(",\"digest\":\"\(SHA256.hex(digest))\"") }
        }
        line.bytes += end.bytes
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

    mutating func string(_ text: String) { QuotedText.append(text, to: &bytes) }
}
