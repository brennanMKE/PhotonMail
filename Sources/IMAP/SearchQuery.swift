package import MailTransport

/// A question for the server's search. Every key in it must match.
package struct SearchQuery: Sendable, Equatable {
    package static let keyLimit = 100
    package static let depthLimit = 10
    /// Longest text to search for, in bytes of UTF-8.
    package static let textLimit = 500

    package indirect enum Key: Sendable, Equatable {
        case from(String), to(String), cc(String), bcc(String), subject(String)
        /// Text in the body, and text anywhere in the message.
        case body(String), text(String)
        case header(name: String, contains: String)
        /// The day the server received the message, on or after and before, in the server's time zone.
        case since(Day), before(Day)
        case seen, unseen, answered, unanswered, flagged, unflagged, draft, notDraft
        case larger(than: UInt32), smaller(than: UInt32)
        case uids(UIDSet)
        case not(Key)
        case or(Key, Key)
        case and([Key])
    }

    package struct Day: Sendable, Equatable {
        let text: String

        package init(year: Int, month: Int, day: Int) throws(CommandValueError) {
            guard (1970...9999).contains(year), (1...12).contains(month) else { throw .malformed }
            let isLeap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
            let days = [31, isLeap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
            guard day >= 1, day <= days[month - 1] else { throw .malformed }
            let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
            text = "\(day)-\(months[month - 1])-\(year)"
        }
    }

    package let keys: [Key]
    /// Only messages at these places in the open folder.
    let positions: Positions?
    /// Some text in it isn't ASCII.
    let needsUTF8: Bool

    /// Counted from 1, which is the oldest message. Without `last`, up to the newest.
    struct Positions: Sendable, Equatable {
        let first: UInt32
        let last: UInt32?
    }

    /// No keys means every message.
    package init(_ keys: [Key]) throws(CommandValueError) { try self.init(keys, at: nil) }

    init(_ keys: [Key], at positions: Positions?) throws(CommandValueError) {
        var checker = Checker()
        for key in keys { try checker.check(key, depth: 1) }
        self.keys = keys
        self.positions = positions
        needsUTF8 = checker.needsUTF8
    }

    private struct Checker {
        var count = 0
        var needsUTF8 = false

        mutating func check(_ key: Key, depth: Int) throws(CommandValueError) {
            guard depth <= depthLimit else { throw .tooDeep(limit: depthLimit) }
            count += 1
            guard count <= keyLimit else { throw .tooMany(limit: keyLimit) }
            switch key {
            case .from(let text), .to(let text), .cc(let text), .bcc(let text), .subject(let text), .body(let text), .text(let text):
                try check(text)
            case .header(let name, let text):
                try checkFieldName(name)
                try check(text)
            case .not(let key):
                try check(key, depth: depth + 1)
            case .or(let first, let second):
                try check(first, depth: depth + 1)
                try check(second, depth: depth + 1)
            case .and(let keys):
                guard !keys.isEmpty else { throw .empty }
                for key in keys { try check(key, depth: depth + 1) }
            case .since, .before, .seen, .unseen, .answered, .unanswered, .flagged, .unflagged, .draft, .notDraft, .larger, .smaller, .uids:
                break
            }
        }

        /// Empty text would match every message that has the field.
        private mutating func check(_ text: String) throws(CommandValueError) {
            guard !text.isEmpty else { throw .empty }
            try checkText(text, limit: textLimit)
            if !text.utf8.allSatisfy({ $0 < 0x80 }) { needsUTF8 = true }
        }
    }
}
