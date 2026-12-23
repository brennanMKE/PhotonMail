package import HTTPCore

/// Picks the text of a message to show and lists its attachments, from the events of a
/// ``MIMEParser``.
///
/// ```swift
/// while let event = try parser.next() { summary.add(event, from: parser.buffer) }
/// ```
///
/// - Text is shown if its type is `text/plain` or `text/html` and it isn't sent as an attachment.
///   A named text inside a multipart counts as an attachment too.
/// - Of a `multipart/alternative` only one version is shown: the preferred kind if there is one,
///   and the last of several of the same kind (RFC 2046 section 5.1.4). A blank version counts only
///   if there is no other. The rest are in ``otherVersions``, because a sender can make them differ.
/// - Everything else is in ``attachments``, also when it is inside a version that isn't shown, so
///   that nothing is hidden. Parts the parser couldn't open are there too.
/// - An attached message is one attachment. Its own text and attachments aren't listed.
///
/// Memory is at most the text limit, a small entry for each part, and buffers for one piece of the
/// input. ``MIMELimits/parts`` limits the entries. The summary can't be copied, because
/// ``CharsetConverter`` can't.
package struct MessageSummary: ~Copyable, Sendable {
    package enum Preference: Sendable, Equatable { case plain, html }

    /// A part without parts of its own, or an attached message.
    package struct Item: Sendable, Equatable {
        /// ``MIMEPart/index``.
        package let part: Int
        /// A name that is safe for saving, or `nil` if the sender gave none.
        package let name: String?
        /// Such as `image/png`. It is what the sender says, except that it is
        /// `application/octet-stream` where the parser demands that, and for names that aren't
        /// valid or have over 127 characters.
        package let type: String
        /// Marked as shown within the message, as images in HTML are.
        package let isInline: Bool
        /// Bytes after decoding. For an attached message, its bytes in this message.
        package fileprivate(set) var size = 0
        /// The body didn't follow its transfer encoding.
        package fileprivate(set) var isDamaged = false
        package fileprivate(set) var issues: MIMEIssues
    }

    /// Text to show. It is valid UTF-8, but can hold control characters and direction marks, and
    /// HTML is as the sender wrote it.
    package struct Text: Sendable {
        package fileprivate(set) var item: Item
        package let isHTML: Bool
        package fileprivate(set) var utf8 = ByteBuffer()
        /// The text limit was reached, so the end is missing.
        package fileprivate(set) var isTruncated = false
        /// The character set is missing or unknown and the text isn't all US-ASCII, so characters
        /// may be wrong.
        package fileprivate(set) var isGuessed = false

        fileprivate var isBlank = true
    }

    package let preference: Preference
    /// Most bytes of UTF-8 kept, for all shown texts together.
    package let textLimit: Int
    /// The texts to show, in order.
    package private(set) var texts: [Text] = []
    package private(set) var attachments: [Item] = []
    /// Texts of a `multipart/alternative` that aren't shown.
    package private(set) var otherVersions: [Item] = []

    /// An open `multipart/alternative`.
    private struct Alternative: Sendable {
        var depth: Int
        /// The rank of the text that counts now, and the part it is in.
        var rank = 0
        var rankedPart: Int?
        /// Whether the current version is shown; `nil` before its first text.
        var isShown: Bool?
        /// The current version's first part, and the first of the whole.
        var versionStart: Int
        let start: Int
    }

    private enum Target: Sendable { case none, text, otherVersion, attachment }

    private var alternatives: [Alternative] = []
    private var target = Target.none
    private var current: Item?
    /// The depth of an attached message whose content is being skipped.
    private var skippedDepth: Int?
    private var decoder = TransferDecoder(.identity)
    private var converter: CharsetConverter?
    private var decoded = ByteBuffer()
    private var converted = ByteBuffer()

    package init(preferring preference: Preference = .plain, textLimit: Int = 1 << 20) {
        precondition(textLimit >= 0, "MessageSummary text limit out of range")
        self.preference = preference
        self.textLimit = textLimit
    }

    /// Adds the next event. `buffer` is ``MIMEParser/buffer``.
    package mutating func add(_ event: MIMEParser.Event, from buffer: ByteBuffer) {
        switch event {
        case .partStarted(let part):
            if skippedDepth == nil { start(part) }
        case .body(let view):
            guard skippedDepth == nil, target != .none else { return }
            decoded.clear()
            buffer.withSpan(of: view) { decoder.decode($0, into: &decoded) }
            addDecoded()
        case .partEnded(let end):
            if let depth = skippedDepth {
                guard end.depth == depth else { return }
                skippedDepth = nil
                current?.size = end.bodySize
                finishItem(end)
            } else if target != .none {
                decoded.clear()
                decoder.finish(into: &decoded)
                addDecoded()
                current?.isDamaged = decoder.isDamaged
                if target == .text { finishText() }
                finishItem(end)
            } else if alternatives.last?.depth == end.depth {
                alternatives.removeLast()
            }
        }
    }

    // MARK: Parts

    private mutating func start(_ part: MIMEPart) {
        if let last = alternatives.indices.last, part.depth == alternatives[last].depth + 1 {
            alternatives[last].isShown = nil
            alternatives[last].versionStart = part.index
        }
        if part.content == .parts {
            if part.type.matches("multipart", "alternative") {
                alternatives.append(Alternative(depth: part.depth, versionStart: part.index, start: part.index))
            }
            return
        }

        let name = AttachmentName(disposition: part.disposition, type: part.type)?.forSaving
        let item = Item(
            part: part.index, name: name, type: Self.typeName(of: part), isInline: part.disposition?.kind == .inline, issues: part.issues)
        current = item
        target = .attachment
        if part.content == .message {
            skippedDepth = part.depth
            return
        }
        decoder = TransferDecoder(part.encoding.decoding)

        let isHTML = part.type.matches("text", "html")
        guard isHTML || part.type.matches("text", "plain"), !part.isUntyped, part.disposition?.kind != .attachment,
            name == nil || part.depth == 0
        else { return }
        let rank = isHTML == (preference == .html) ? 2 : 1
        guard claim(rank: rank, for: part.index) else {
            target = .otherVersion
            return
        }
        target = .text
        texts.append(Text(item: item, isHTML: isHTML))
        let charset: Charset
        if !part.type.isDefault, let name = part.type.charset {
            charset = part.type.bytes.withSpan(of: name) { Charset(name: $0) }
        } else {
            // US-ASCII by the standard, but often something else. This guesses.
            charset = .other(Array("unknown-8bit".utf8))
        }
        converter = CharsetConverter(from: charset)
    }

    /// Whether a text is to be shown, according to every `multipart/alternative` around it. If so,
    /// earlier versions make way for it.
    private mutating func claim(rank: Int, for part: Int) -> Bool {
        for index in alternatives.indices {
            if alternatives[index].isShown == nil { alternatives[index].isShown = rank >= alternatives[index].rank }
            guard alternatives[index].isShown == true else { return false }
        }
        for index in alternatives.indices {
            let alternative = alternatives[index]
            texts.removeAll { text in
                guard text.item.part >= alternative.start, text.item.part < alternative.versionStart else { return false }
                otherVersions.append(text.item)
                return true
            }
            if rank >= alternative.rank {
                alternatives[index].rank = rank
                alternatives[index].rankedPart = part
            }
        }
        return true
    }

    private mutating func finishText() {
        converted.clear()
        converter?.finish(into: &converted)
        addText()
        converter = nil
        guard let text = texts.last, text.isBlank, !text.isTruncated else { return }
        for index in alternatives.indices where alternatives[index].rankedPart == text.item.part {
            alternatives[index].rank = 0
        }
    }

    private mutating func finishItem(_ end: MIMEPartEnd) {
        guard var item = current else { return }
        item.issues = end.issues
        switch target {
        case .text: texts[texts.count - 1].item = item
        case .otherVersion: otherVersions.append(item)
        case .attachment, .none: attachments.append(item)
        }
        current = nil
        target = .none
    }

    // MARK: Bytes

    private mutating func addDecoded() {
        current?.size += decoded.readableBytes
        guard target == .text, texts.last?.isTruncated == false else { return }
        converted.clear()
        decoded.withReadableSpan { converter?.convert($0, into: &converted) }
        addText()
    }

    /// Adds what fits of the converted text, cut between characters.
    private mutating func addText() {
        let last = texts.count - 1
        guard !texts[last].isTruncated, !converted.isEmpty else { return }
        let room = textLimit - texts.reduce(0) { $0 + $1.utf8.readableBytes }
        let isUnknown = converter?.isGuessed == true
        converted.withReadableSpan { bytes in
            var count = bytes.count
            if count > room {
                texts[last].isTruncated = true
                count = room
                while count > 0, bytes[count] & 0xC0 == 0x80 { count -= 1 }
            }
            for index in 0..<count {
                let byte = bytes[index]
                if byte > 0x20 { texts[last].isBlank = false }
                if byte >= 0x80, isUnknown { texts[last].isGuessed = true }
            }
            texts[last].utf8.append(contentsOf: bytes.extracting(first: count))
        }
    }

    private static func typeName(of part: MIMEPart) -> String {
        let type = part.type
        guard !part.isUntyped, isShortName(type.type, in: type.bytes), isShortName(type.subtype, in: type.bytes) else {
            return "application/octet-stream"
        }
        return type.type.string(in: type.bytes) + "/" + type.subtype.string(in: type.bytes)
    }

    /// RFC 6838 section 4.2: at most 127 characters, all of them US-ASCII.
    private static func isShortName(_ name: ByteView, in bytes: ByteBuffer) -> Bool {
        name.length <= 127 && bytes.withSpan(of: name) { name in
            for index in name.indices where name[index] > 0x7E || name[index] < 0x21 { return false }
            return true
        }
    }
}
