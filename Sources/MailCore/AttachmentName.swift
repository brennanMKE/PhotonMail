/// The file name a sender gave a part. The sender may be an attacker.
package struct AttachmentName: Sendable, Equatable {
    /// The name as sent. Never use it as a path. It can contain control characters and direction
    /// marks, so show ``forSaving`` instead, or escape it.
    package let original: String
    /// A name that is safe to create in a directory; see ``safeName(for:)``.
    package let forSaving: String

    /// The most UTF-8 bytes in ``forSaving``. File systems allow 255; this leaves room for a
    /// suffix such as ` (2)` or `.part`.
    package static let maximumLength = 200
    /// The name used when nothing of the original can be kept.
    package static let fallback = "attachment"
    /// Longest extension, with its dot, that is kept when a name is cut.
    private static let maximumExtension = 20

    /// Takes `filename` from the disposition, or else `name` from the type. Returns `nil` if both
    /// are missing or empty.
    package init?(disposition: ContentDisposition?, type: ContentType) {
        func text(_ parameters: MIMEParameters?, _ name: StaticString) -> String? {
            guard let parameters, let found = parameters.first(named: name), !found.value.isEmpty else { return nil }
            return parameters.text(of: found)
        }
        guard let name = text(disposition?.parameters, "filename") ?? text(type.parameters, "name") else { return nil }
        self.init(name)
    }

    package init(_ original: String) {
        self.original = original
        forSaving = Self.safeName(for: original)
    }

    /// Makes one path component that is valid on macOS, Linux and Windows and shows what it is.
    ///
    /// - Only the part after the last `/` or `\` is kept, without a drive such as `C:`.
    /// - Control characters, direction marks and other invisible characters are removed. Any run of
    ///   spaces becomes one space, so it can't push the extension out of view.
    /// - Characters Windows refuses, and those that look like or can be normalized to a separator or
    ///   a dot, become `_`.
    /// - Dots and spaces at either end are removed, so the name isn't hidden, `.` or `..`.
    /// - A leading `-` or `~` becomes `_`, and Windows device names such as `NUL` get a `_` in front.
    /// - Names are cut to ``maximumLength``, keeping a short extension.
    ///
    /// The extension can still be a dangerous one. The name isn't unique, and the file system may
    /// take names that differ in case or Unicode normalization for the same file, so create the file
    /// only if it doesn't exist.
    package static func safeName(for original: String) -> String {
        // Works on scalars: in a `Character`, a combining mark could hide a separator.
        var name = lastComponent(of: original.unicodeScalars)
        trimStart(&name)
        if name.count >= 2, name[1] == ":", name[0].properties.isAlphabetic, name[0].isASCII {
            name.removeFirst(2)
            trimStart(&name)
        }
        for index in name.indices where isReplaced(name[index]) { name[index] = "_" }
        trimEnd(&name)
        guard let first = name.first else { return fallback }
        if first == "-" || first == "~" { name[0] = "_" }
        if isDeviceName(name) { name.insert("_", at: 0) }
        cut(&name)
        var result = String.UnicodeScalarView()
        result.append(contentsOf: name)
        return String(result)
    }

    /// The last component that isn't empty, without invisible characters and repeated spaces.
    private static func lastComponent(of original: String.UnicodeScalarView) -> [Unicode.Scalar] {
        var name: [Unicode.Scalar] = []
        var isComplete = false
        for scalar in original {
            if scalar == "/" || scalar == "\\" {
                isComplete = true
                continue
            }
            var kept = scalar
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: continue
            case .spaceSeparator: kept = " "
            default: if scalar.properties.isDefaultIgnorableCodePoint { continue }
            }
            if isComplete {
                name.removeAll(keepingCapacity: true)
                isComplete = false
            }
            if kept == " ", name.last == " " { continue }
            name.append(kept)
        }
        return name
    }

    private static func isDotOrSpace(_ scalar: Unicode.Scalar) -> Bool { scalar == "." || scalar == " " }

    private static func trimStart(_ name: inout [Unicode.Scalar]) { name.removeFirst(name.prefix(while: isDotOrSpace).count) }

    private static func trimEnd(_ name: inout [Unicode.Scalar]) {
        while let last = name.last, isDotOrSpace(last) { name.removeLast() }
    }

    private static func isReplaced(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "<", ">", ":", "\"", "|", "?", "*": true
        // Look like `/`, `\` or `:`, or become them in compatibility normalization (NFKC).
        case "\u{2044}", "\u{2215}", "\u{29F8}", "\u{FF0F}", "\u{2216}", "\u{29F5}", "\u{29F9}", "\u{FE68}", "\u{FF3C}": true
        case "\u{2100}", "\u{2101}", "\u{2105}", "\u{2106}", "\u{2236}", "\u{A789}", "\u{FE13}", "\u{FE55}", "\u{FF1A}": true
        // The same for `.`, `..` and `...`.
        case "\u{2024}", "\u{2025}", "\u{2026}", "\u{FE19}", "\u{FE30}", "\u{FE52}", "\u{FF0E}": true
        default: scalar.properties.generalCategory == .unassigned || scalar.properties.generalCategory == .privateUse
        }
    }

    /// Windows reserves these whatever extension follows.
    private static func isDeviceName(_ name: [Unicode.Scalar]) -> Bool {
        var base = name.prefix { $0 != "." }
        while base.last == " " { base.removeLast() }
        guard base.count <= 7 else { return false }
        var text = ""
        for scalar in base { text.unicodeScalars.append(scalar) }
        switch text.uppercased() {
        case "CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$": return true
        case let port where port.hasPrefix("COM") || port.hasPrefix("LPT"):
            guard base.count == 4, let digit = base.last else { return false }
            return digit >= "0" && digit <= "9" || digit == "\u{B9}" || digit == "\u{B2}" || digit == "\u{B3}"
        default: return false
        }
    }

    private static func cut(_ name: inout [Unicode.Scalar]) {
        func length(_ scalars: ArraySlice<Unicode.Scalar>) -> Int { scalars.reduce(0) { $0 + UTF8.width($1) } }
        guard length(name[...]) > maximumLength else { return }
        var ending: ArraySlice<Unicode.Scalar> = []
        if let dot = name.lastIndex(of: "."), length(name[dot...]) <= maximumExtension { ending = name[dot...] }
        var room = maximumLength - length(ending)
        var end = 0
        while UTF8.width(name[end]) <= room {
            room -= UTF8.width(name[end])
            end += 1
        }
        var short = Array(name[..<end])
        trimEnd(&short)
        name = short + ending
    }
}
