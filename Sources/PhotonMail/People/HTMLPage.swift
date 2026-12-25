import AuditLog
import HTTPCore

/// Writes a page. Markup can only be a `StaticString`, so text from a mail, an agent or a request can never become
/// markup: it goes through ``text(_:)``, which escapes it and makes hidden characters visible.
struct HTMLPage {
    /// The only style there is. Its hash is in ``security``, so no other one works, and no script at all.
    static let style: StaticString = """
        body{font:16px/1.5 system-ui,sans-serif;max-width:60rem;margin:2rem auto;padding:0 1rem;color:#1d1d1f;background:#fff}\
        table{border-collapse:collapse;width:100%}th,td{text-align:left;vertical-align:top;padding:.4rem .8rem .4rem 0;border-bottom:1px solid #ddd}\
        mark{background:#ffd60a;color:#000;border-radius:3px;padding:0 .2em;font:.85em ui-monospace,monospace}\
        .text{white-space:break-spaces;overflow-wrap:anywhere;border:1px solid #999;border-radius:6px;padding:1rem}\
        .warning{border-left:4px solid #d70015;padding:.2rem 1rem;background:#fff1f0;color:#1d1d1f}\
        td,h1,h2,p{overflow-wrap:anywhere}button{font:inherit;padding:.5rem 1.2rem;margin-right:1rem}form{display:inline}
        """
    /// A test compares the hash with ``style``.
    static let security: StaticString = """
        default-src 'none'; style-src 'sha256-foIpLf+yOHQVdWDy4gCmTSC+dfOyvAt+tOIdzJsMtgA='; form-action 'self'; base-uri 'none'; frame-ancestors 'none'
        """
    /// Marks on one letter. More of them could cover the lines around it.
    static let markLimit = 3
    /// Empty lines in a row. More could push what follows out of sight.
    static let emptyLineLimit = 2
    /// Spaces in a row. More could do the same, because lines are wrapped.
    static let spaceLimit = 40

    private(set) var bytes: [UInt8] = []

    /// - Parameters:
    ///   - refresh: loads the page again every few seconds, for something that is about to change.
    ///   - next: an address of another site that is opened at once.
    init(title: StaticString, refresh: Bool = false, next: String? = nil) {
        markup("<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width\">")
        if refresh { markup("<meta http-equiv=\"refresh\" content=\"3\">") }
        if let next {
            markup("<meta http-equiv=\"refresh\" content=\"0;url=")
            address(next)
            markup("\">")
        }
        markup("<title>")
        markup(title)
        markup(" - PhotonMail</title><style>")
        markup(Self.style)
        markup("</style></head><body><h1>")
        markup(title)
        markup("</h1>")
    }

    mutating func markup(_ text: StaticString) { text.withUTF8Buffer { bytes += $0 } }

    /// One line of text. Everything that can't be seen, also a line break, is shown as its number.
    mutating func text(_ text: String) {
        markup("<bdi>")
        line(text)
        markup("</bdi>")
    }

    /// Text with line breaks. Many empty lines are shown as their number.
    mutating func lines(_ text: some StringProtocol) {
        markup("<div class=\"text\" dir=\"auto\">")
        var empty = 0
        for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            if line.utf8.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }) {
                empty += 1
                if empty <= Self.emptyLineLimit, index > 0 { markup("\n") }
                continue
            }
            endEmptyLines(&empty)
            if index > 0 { markup("\n") }
            self.line(line)
        }
        endEmptyLines(&empty)
        markup("</div>")
    }

    private mutating func line(_ text: some StringProtocol) {
        var (canCombine, marks, spaces) = (false, 0, 0)
        func hidden(_ page: inout HTMLPage) {
            if spaces > Self.spaceLimit {
                page.markup("<mark>")
                page.number(spaces - Self.spaceLimit)
                page.markup(" more spaces</mark>")
                // A mark must not change the end of ours.
                canCombine = false
            }
            spaces = 0
        }
        for scalar in text.unicodeScalars {
            if scalar == " " {
                spaces += 1
                if spaces > Self.spaceLimit { continue }
            } else { hidden(&self) }
            add(scalar, &canCombine, &marks)
        }
        hidden(&self)
    }

    private mutating func endEmptyLines(_ count: inout Int) {
        if count > Self.emptyLineLimit {
            markup("\n<mark>")
            number(count - Self.emptyLineLimit)
            markup(" more empty lines</mark>")
        }
        count = 0
    }

    /// Part of an address of our own, for the value of an attribute. It is made of PhotonMail's path and of IDs.
    mutating func path(_ parts: String...) {
        for part in parts {
            let isPlain = part.utf8.allSatisfy { byte in
                switch byte {
                case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x2E, 0x2F, 0x5F: true
                default: false
                }
            }
            precondition(isPlain, "only for paths of our own")
            bytes += part.utf8
        }
    }

    /// An address of another site, for the value of an attribute. Anything but `https` leads nowhere.
    mutating func address(_ address: String) {
        guard address.hasPrefix("https://"), address.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else { return }
        for byte in address.utf8 {
            switch byte {
            case 0x22, 0x26, 0x27, 0x3C, 0x3E:
                markup("&#")
                number(Int(byte))
                markup(";")
            default: bytes.append(byte)
            }
        }
    }

    mutating func number(_ number: Int) { bytes += String(number).utf8 }

    private mutating func add(_ scalar: Unicode.Scalar, _ canCombine: inout Bool, _ marks: inout Int) {
        switch scalar {
        case "&": markup("&amp;")
        case "<": markup("&lt;")
        case ">": markup("&gt;")
        case "\"": markup("&quot;")
        case "'": markup("&#39;")
        default:
            let isMark = switch scalar.properties.generalCategory {
            case .nonspacingMark, .enclosingMark, .spacingMark: true
            default: false
            }
            marks = isMark ? marks + 1 : 0
            if marks > Self.markLimit || QuotedText.mustEscape(scalar, canCombine: canCombine) {
                markup("<mark>U+")
                let digits = String(scalar.value, radix: 16, uppercase: true)
                bytes += String(repeating: "0", count: max(0, 4 - digits.count)).utf8
                bytes += digits.utf8
                markup("</mark>")
                canCombine = false
            } else {
                bytes += UTF8.encode(scalar)!
                canCombine = true
            }
            return
        }
        (canCombine, marks) = (false, 0)
    }

    consuming func response(_ status: HTTPStatus = .ok) -> HTTPResponse {
        markup("</body></html>\n")
        var response = HTTPResponse(status: status, body: .bytes(ByteBuffer(bytes: bytes)))
        response.headers.append(.contentType, "text/html; charset=utf-8")
        return response.forPeople()
    }
}

extension HTTPResponse {
    /// With what every response to a browser has: no copy is kept, no other page shows it in a frame, and nothing but its
    /// own style is loaded.
    func forPeople() -> HTTPResponse {
        var response = self
        for name in [HTTPFieldName.cacheControl, .xContentTypeOptions] { response.headers.removeAll(name) }
        response.headers.append(.cacheControl, "no-store")
        response.headers.append(.xContentTypeOptions, "nosniff")
        // The pages for signing in have a stricter one of their own.
        if !response.headers.contains(.contentSecurityPolicy) { response.headers.append(.contentSecurityPolicy, HTMLPage.security) }
        response.headers.append(name: "x-frame-options", value: "DENY" as StaticString)
        // Not `no-referrer`: with that, browsers don't say that a form comes from this site.
        response.headers.append(name: "referrer-policy", value: "same-origin" as StaticString)
        response.headers.append(name: "cross-origin-opener-policy", value: "same-origin" as StaticString)
        response.headers.append(name: "cross-origin-resource-policy", value: "same-origin" as StaticString)
        return response
    }

    static func redirect(_ location: String) -> HTTPResponse {
        var response = HTTPResponse(status: .seeOther)
        response.headers.append(.location, string: location)
        return response.forPeople()
    }
}
