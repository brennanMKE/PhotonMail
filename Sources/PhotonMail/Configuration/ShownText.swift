import AgentInterface
import AuditLog

/// Text from the file, made safe to show.
enum ShownText {
    /// More characters than this are cut off in a message about a problem.
    static let limit = 200

    /// All of it, in quotes.
    static func quoted(_ text: String) -> String { QuotedText.quoted(text) }

    /// For messages about problems, because a wrong file may hold anything.
    static func shortened(_ text: String) -> String {
        let scalars = text.unicodeScalars
        guard let end = scalars.index(scalars.startIndex, offsetBy: limit, limitedBy: scalars.endIndex),
              end < scalars.endIndex
        else { return quoted(text) }
        return quoted(String(scalars[..<end])) + "..."
    }

    static func path(_ steps: [JSONStep]) -> String {
        var path = ""
        for step in steps {
            switch step {
            case .index(let index): path += "[\(index)]"
            case .key(let key):
                if !path.isEmpty { path += "." }
                let text = String(decoding: key, as: UTF8.self)
                path += isPlain(key) ? text : shortened(text)
            }
        }
        return path
    }

    private static func isPlain(_ key: [UInt8]) -> Bool {
        !key.isEmpty && key.count <= limit && key.allSatisfy { byte in
            switch byte {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x5F: true
            default: false
            }
        }
    }

    /// The same for names that look the same or nearly so: it ignores case, spaces and characters
    /// that can't be seen. Swift already compares composed and decomposed letters as equal. Letters
    /// of different scripts that look alike stay different.
    static func looks(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars
        where !scalar.properties.isWhitespace && !scalar.properties.isDefaultIgnorableCodePoint {
            scalars.append(scalar)
        }
        return String(scalars).lowercased()
    }

    /// The one of `names` that `text` is probably a typing mistake for.
    static func nearest(to text: String, in names: some Sequence<String>) -> String? {
        let wanted = Array(text.lowercased().unicodeScalars.prefix(65))
        guard wanted.count <= 64 else { return nil }
        var best: (name: String, distance: Int)?
        // A long list is not worth the time.
        for name in names.prefix(200) {
            let candidate = Array(name.lowercased().unicodeScalars.prefix(65))
            guard abs(candidate.count - wanted.count) <= 2 else { continue }
            let distance = distance(wanted, candidate)
            if distance <= 2, distance * 2 <= wanted.count, distance < best?.distance ?? .max {
                best = (name, distance)
            }
        }
        return best?.name
    }

    /// How many characters have to be added, removed or replaced.
    private static func distance(_ a: [Unicode.Scalar], _ b: [Unicode.Scalar]) -> Int {
        var row = Array(0...b.count)
        for (i, x) in a.enumerated() {
            var diagonal = row[0]
            row[0] = i + 1
            for (j, y) in b.enumerated() {
                let replaced = diagonal + (x == y ? 0 : 1)
                diagonal = row[j + 1]
                row[j + 1] = min(replaced, diagonal + 1, row[j] + 1)
            }
        }
        return row[b.count]
    }
}
