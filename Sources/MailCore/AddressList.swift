import HTTPCore

/// An email address, split at its `@`.
///
/// Equal addresses reach the same mailbox as far as a sender can know: the domain ignores case,
/// and the local part doesn't, because only its own server may decide that.
package struct EmailAddress: Sendable, Hashable, CustomStringConvertible {
    /// The part before the `@`, without quotes.
    package let localPart: [UInt8]
    /// The part after the `@`, with ASCII letters in lower case. An address literal keeps its brackets.
    package let domain: [UInt8]

    fileprivate init(localPart: [UInt8], domain: [UInt8]) {
        self.localPart = localPart
        self.domain = domain.map { (0x41...0x5A).contains($0) ? $0 | 0x20 : $0 }
    }

    /// The address as text, with quotes if the local part needs them.
    package var description: String {
        var local = localPart
        if !isDotAtom(local) {
            local = [0x22] + local.flatMap { $0 == 0x22 || $0 == 0x5C ? [0x5C, $0] : [$0] } + [0x22]
        }
        return String(decoding: local + [0x40] + domain, as: UTF8.self)
    }
}

/// An address with the name shown beside it.
package struct Mailbox: Sendable, Hashable {
    /// The display name without its quotes. Encoded words are still encoded: decode them only for
    /// showing, because decoded text must never be parsed as an address.
    package fileprivate(set) var name: [UInt8]?
    package fileprivate(set) var address: EmailAddress

    /// The name has an `@`, so it may pose as another address. Show both when that matters. Names
    /// hidden in encoded words are not covered: check them after decoding.
    package var nameLooksLikeAddress: Bool { name?.contains(0x40) ?? false }
}

/// The parsed value of an address header, such as `From`, `To` or `Reply-To` (RFC 5322 section 3.4).
///
/// The parser never guesses. Whatever it can't read, or other software might read differently, adds
/// to ``doubts``. **Access checks must refuse a list with doubts:** one unreadable part can change
/// where the next address starts.
package struct AddressList: Sendable, Equatable {
    package struct Limits: Sendable, Equatable {
        /// Bytes in the value.
        package var bytes: Int
        /// Mailboxes in the list, counting those in groups.
        package var mailboxes: Int
        /// Comments inside comments.
        package var commentDepth: Int

        package init(bytes: Int = 64 * 1024, mailboxes: Int = 1000, commentDepth: Int = 16) {
            self.bytes = bytes
            self.mailboxes = mailboxes
            self.commentDepth = commentDepth
        }
    }

    package struct Doubts: OptionSet, Sendable, Hashable {
        package let rawValue: Int
        package init(rawValue: Int) { self.rawValue = rawValue }

        /// Something isn't an address. The rest of that item was skipped.
        package static let syntax = Doubts(rawValue: 1 << 0)
        /// White space or a comment inside an address, or a route before it. Obsolete, and read
        /// differently by different software.
        package static let obsoleteForm = Doubts(rawValue: 1 << 1)
        /// A quoted local part with characters that are special elsewhere, such as `"a@b.com"@c.com`.
        package static let unusualLocalPart = Doubts(rawValue: 1 << 2)
        /// An unquoted display name has an `@`, as in `a@b.com <c@d.com>`.
        package static let addressInName = Doubts(rawValue: 1 << 3)
        /// A control character, or bytes that aren't UTF-8.
        package static let invalidCharacters = Doubts(rawValue: 1 << 4)
        /// Over a limit. The list is incomplete.
        package static let overLimit = Doubts(rawValue: 1 << 5)
    }

    package enum Item: Sendable, Equatable {
        case mailbox(Mailbox)
        case group(name: [UInt8], members: [Mailbox])
    }

    package fileprivate(set) var items: [Item] = []
    package fileprivate(set) var doubts: Doubts = []

    /// Every mailbox, including those in groups.
    package var mailboxes: [Mailbox] {
        items.flatMap { item in
            switch item {
            case .mailbox(let mailbox): [mailbox]
            case .group(_, let members): members
            }
        }
    }

    /// Parses the unfolded value of a header.
    package init(parsing value: Span<UInt8>, limits: Limits = Limits()) {
        guard value.count <= limits.bytes else {
            doubts = .overLimit
            return
        }
        var tokenizer = Tokenizer(depthLimit: limits.commentDepth)
        let tokens = tokenizer.tokens(in: value)
        doubts = tokenizer.doubts
        guard !doubts.contains(.overLimit) else { return }
        var parser = Parser(tokens: tokens, mailboxLimit: limits.mailboxes)
        parser.parse()
        items = parser.items
        doubts.formUnion(parser.doubts)
    }

    /// Parses the value of `field`, which must come from `header`.
    package init(parsing field: HeaderBlock.Field, in header: HeaderBlock, limits: Limits = Limits()) {
        guard field.rawValue.length <= limits.bytes else {
            doubts = .overLimit
            return
        }
        var value = ByteBuffer()
        header.appendValue(of: field, to: &value)
        self = value.withReadableSpan { AddressList(parsing: $0, limits: limits) }
    }
}

// MARK: - Characters

/// RFC 5322 `atext`, and the bytes of non-ASCII characters (RFC 6532).
private func isAtomCharacter(_ byte: UInt8) -> Bool {
    switch byte {
    case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x80...0xFF: true
    // ! # $ % & ' * + - / = ? ^ _ ` { | } ~
    case 0x21, 0x23...0x27, 0x2A, 0x2B, 0x2D, 0x2F, 0x3D, 0x3F, 0x5E...0x60, 0x7B...0x7E: true
    default: false
    }
}

/// Whether `bytes` are atoms with single dots between them, so need no quotes.
private func isDotAtom(_ bytes: [UInt8]) -> Bool {
    bytes.split(separator: 0x2E, omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0.allSatisfy(isAtomCharacter) }
}

private func isControl(_ byte: UInt8) -> Bool { byte < 0x20 || byte == 0x7F }

// MARK: - Tokens

private struct Token {
    enum Kind: Equatable {
        case atom, quoted, domainLiteral
        case dot, at, less, greater, comma, colon, semicolon
        /// A character that can't appear here.
        case invalid
    }

    var kind: Kind
    /// The text of an atom, the unescaped text of a quoted string, or a literal with its brackets.
    var text: [UInt8] = []
    var hasSpaceBefore = false
    var hasCommentBefore = false
}

private struct Tokenizer {
    let depthLimit: Int
    var doubts: AddressList.Doubts = []

    init(depthLimit: Int) { self.depthLimit = depthLimit }

    mutating func tokens(in input: Span<UInt8>) -> [Token] {
        var tokens: [Token] = []
        var index = 0
        var space = false
        var comment = false
        checkUTF8(input)

        while index < input.count {
            let byte = input[index]
            var token = Token(kind: .invalid)
            switch byte {
            case 0x20, 0x09:
                space = true
                index += 1
                continue
            case 0x28:
                comment = true
                index = skipComment(in: input, from: index)
                if doubts.contains(.overLimit) { return tokens }
                continue
            case 0x22:
                token.kind = .quoted
                (token.text, index) = quotedString(in: input, from: index)
            case 0x5B:
                token.kind = .domainLiteral
                (token.text, index) = domainLiteral(in: input, from: index)
            case 0x2E: (token.kind, index) = (.dot, index + 1)
            case 0x40: (token.kind, index) = (.at, index + 1)
            case 0x3C: (token.kind, index) = (.less, index + 1)
            case 0x3E: (token.kind, index) = (.greater, index + 1)
            case 0x2C: (token.kind, index) = (.comma, index + 1)
            case 0x3A: (token.kind, index) = (.colon, index + 1)
            case 0x3B: (token.kind, index) = (.semicolon, index + 1)
            case _ where isAtomCharacter(byte):
                token.kind = .atom
                while index < input.count, isAtomCharacter(input[index]) {
                    token.text.append(input[index])
                    index += 1
                }
            default:
                if isControl(byte) { doubts.insert(.invalidCharacters) }
                index += 1
            }
            token.hasSpaceBefore = space
            token.hasCommentBefore = comment
            (space, comment) = (false, false)
            tokens.append(token)
        }
        return tokens
    }

    private mutating func checkUTF8(_ input: Span<UInt8>) {
        var bytes: [UInt8] = []
        for index in input.indices where input[index] >= 0x80 {
            // Only now is a copy worth making.
            bytes.reserveCapacity(input.count)
            for index in input.indices { bytes.append(input[index]) }
            break
        }
        if String(validating: bytes, as: UTF8.self) == nil { doubts.insert(.invalidCharacters) }
    }

    /// Returns the index after the comment that starts at `start`.
    private mutating func skipComment(in input: Span<UInt8>, from start: Int) -> Int {
        var index = start
        var depth = 0
        while index < input.count {
            switch input[index] {
            case 0x28:
                depth += 1
                if depth > depthLimit {
                    doubts.insert(.overLimit)
                    return input.count
                }
            case 0x29:
                depth -= 1
                if depth == 0 { return index + 1 }
            case 0x5C:
                index += 1
            case let byte where isControl(byte) && byte != 0x09:
                doubts.insert(.invalidCharacters)
            default:
                break
            }
            index += 1
        }
        doubts.insert(.syntax)   // never closed
        return input.count
    }

    private mutating func quotedString(in input: Span<UInt8>, from start: Int) -> ([UInt8], Int) {
        var text: [UInt8] = []
        var index = start + 1
        while index < input.count {
            var byte = input[index]
            if byte == 0x22 { return (text, index + 1) }
            if byte == 0x5C, index + 1 < input.count {
                index += 1
                byte = input[index]
            }
            if isControl(byte), byte != 0x09 { doubts.insert(.invalidCharacters) }
            text.append(byte)
            index += 1
        }
        doubts.insert(.syntax)   // never closed
        return (text, input.count)
    }

    private mutating func domainLiteral(in input: Span<UInt8>, from start: Int) -> ([UInt8], Int) {
        var text: [UInt8] = [0x5B]
        var index = start + 1
        while index < input.count {
            let byte = input[index]
            index += 1
            text.append(byte)
            if byte == 0x5D { return (text, index) }
            // An IP address and its tag, such as [IPv6:2001:db8::1].
            switch byte {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2E, 0x3A, 0x2D: break
            default: doubts.insert(isControl(byte) ? .invalidCharacters : .syntax)
            }
        }
        doubts.insert(.syntax)   // never closed
        return (text, input.count)
    }
}

// MARK: - Grammar

private struct Parser {
    let tokens: [Token]
    let mailboxLimit: Int
    var items: [AddressList.Item] = []
    var doubts: AddressList.Doubts = []

    private var index = 0
    private var mailboxCount = 0
    /// The group being read.
    private var group: (name: [UInt8], members: [Mailbox])?

    init(tokens: [Token], mailboxLimit: Int) {
        self.tokens = tokens
        self.mailboxLimit = mailboxLimit
    }

    private var kind: Token.Kind? { index < tokens.count ? tokens[index].kind : nil }

    mutating func parse() {
        while index < tokens.count, !doubts.contains(.overLimit) {
            switch kind {
            case .comma: index += 1   // empty items are allowed
            case .semicolon: endGroup()
            default: parseItem()
            }
        }
        if let group {
            doubts.insert(.syntax)   // no semicolon
            items.append(.group(name: group.name, members: group.members))
        }
    }

    private mutating func endGroup() {
        index += 1
        guard let group else {
            doubts.insert(.syntax)
            return
        }
        items.append(.group(name: group.name, members: group.members))
        self.group = nil
        if let kind, kind != .comma { doubts.insert(.syntax) }
    }

    private mutating func parseItem() {
        let start = index
        while let kind, [.atom, .quoted, .dot, .at, .domainLiteral].contains(kind) { index += 1 }
        let words = tokens[start..<index]

        switch kind {
        case nil, .comma, .semicolon:
            if let address = address(from: words) { add(Mailbox(name: nil, address: address)) }
        case .less:
            index += 1
            parseAngleAddress(name: words)
        case .colon where group == nil && !words.isEmpty && !words.contains { $0.kind == .at }:
            index += 1
            group = (text(of: words), [])
        default:
            skipItem()
        }
    }

    private mutating func parseAngleAddress(name words: ArraySlice<Token>) {
        var start = index
        while let kind, kind != .greater, kind != .less { index += 1 }
        guard kind == .greater else { return skipItem() }
        // An obsolete route: <@relay.example,@other.example:user@example.com>
        if tokens[start].kind == .at, let colon = tokens[start..<index].firstIndex(where: { $0.kind == .colon }) {
            doubts.insert(.obsoleteForm)
            start = colon + 1
        }
        let address = address(from: tokens[start..<index])
        index += 1
        if words.contains(where: { $0.kind == .at }) { doubts.insert(.addressInName) }
        if words.contains(where: { $0.kind == .domainLiteral }) { doubts.insert(.syntax) }
        if let address { add(Mailbox(name: words.isEmpty ? nil : text(of: words), address: address)) }
        if let kind, kind != .comma, !(kind == .semicolon && group != nil) { skipItem() }
    }

    /// Gives up on the current item.
    private mutating func skipItem() {
        doubts.insert(.syntax)
        while let kind, kind != .comma, kind != .semicolon { index += 1 }
    }

    private mutating func add(_ mailbox: Mailbox) {
        mailboxCount += 1
        guard mailboxCount <= mailboxLimit else {
            doubts.insert(.overLimit)
            return
        }
        if group != nil { group?.members.append(mailbox) } else { items.append(.mailbox(mailbox)) }
    }

    /// The display name as written, with one space for each run of white space.
    private func text(of words: ArraySlice<Token>) -> [UInt8] {
        var text: [UInt8] = []
        for word in words {
            if word.hasSpaceBefore || word.hasCommentBefore, !text.isEmpty { text.append(0x20) }
            switch word.kind {
            case .dot: text.append(0x2E)
            case .at: text.append(0x40)
            default: text += word.text
            }
        }
        return text
    }

    /// Reads `words` as `local@domain`, or records a doubt and returns `nil`.
    private mutating func address(from words: ArraySlice<Token>) -> EmailAddress? {
        guard let at = words.firstIndex(where: { $0.kind == .at }),
              let local = dotted(words[..<at], allowing: [.atom, .quoted]),
              let domain = domain(from: words[(at + 1)...]),
              !local.isEmpty, local.count + domain.count < 254   // RFC 5321 section 4.5.3.1.3
        else {
            doubts.insert(.syntax)
            return nil
        }
        if words.dropFirst().contains(where: { $0.hasSpaceBefore || $0.hasCommentBefore }) { doubts.insert(.obsoleteForm) }
        if !isDotAtom(local) { doubts.insert(.unusualLocalPart) }
        return EmailAddress(localPart: local, domain: domain)
    }

    private func domain(from words: ArraySlice<Token>) -> [UInt8]? {
        if words.count == 1, let word = words.first, word.kind == .domainLiteral { return word.text }
        guard let domain = dotted(words, allowing: [.atom]) else { return nil }
        let isValid = domain.allSatisfy { byte in
            switch byte {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x2E, 0x5F, 0x80...0xFF: true
            default: false
            }
        }
        return isValid ? domain : nil
    }

    /// Joins words that alternate with single dots.
    private func dotted(_ words: ArraySlice<Token>, allowing kinds: [Token.Kind]) -> [UInt8]? {
        guard words.count % 2 == 1 else { return nil }
        var text: [UInt8] = []
        for (offset, word) in words.enumerated() {
            if offset % 2 == 1 {
                guard word.kind == .dot else { return nil }
                text.append(0x2E)
            } else {
                guard kinds.contains(word.kind) else { return nil }
                text += word.text
            }
        }
        return text
    }
}
