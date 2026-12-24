import HTTPCore

/// Reads one complete response (RFC 9051 section 9, and RFC 3501 where it differs).
struct ResponseCursor {
    struct Literal {
        /// Where its bytes are, or would be, in the response.
        var offset: Int
        var size: Int
        /// The bytes are in the response. If not, they were handed on.
        var isKept: Bool
    }

    private(set) var bytes: ByteBuffer
    private let literals: ArraySlice<Literal>
    private let limits: ResponseLimits
    private var position: Int
    /// The end of what was received. Strings without their escapes come after it.
    private let end: Int
    private var nextLiteral = 0
    private var depth = 0

    init(bytes: ByteBuffer, literals: [Literal], limits: ResponseLimits) {
        self.bytes = bytes
        self.literals = literals[...]
        self.limits = limits
        position = bytes.readerIndex
        end = bytes.writerIndex
    }

    // MARK: Which response

    mutating func response() throws(ResponseError) -> Response.Content {
        if skip(UInt8(ascii: "+")) {
            _ = skip(UInt8(ascii: " "))
            return .continuation(text: rest())
        }
        guard skip(UInt8(ascii: "*")) else {
            let tag = try atom()
            try space()
            guard let status = try status(), status.condition != .preauth, status.condition != .bye else { throw .malformed }
            return .tagged(tag: tag, status)
        }
        try space()
        if let status = try status() { return .status(status) }
        let content = isDigit ? try numbered() : try named()
        // Unknown responses aren't read, so there is nothing to compare the end with.
        guard content == .other || position == end else { throw .malformed }
        return content
    }

    private mutating func numbered() throws(ResponseError) -> Response.Content {
        let number = try number32()
        try space()
        let name = try atom()
        if matches(name, "EXISTS") { return .exists(number) }
        guard number > 0 else { throw .malformed }
        if matches(name, "EXPUNGE") { return .expunge(number) }
        guard matches(name, "FETCH") else { return .other }
        try space()
        return .fetch(try fetch(number))
    }

    private mutating func named() throws(ResponseError) -> Response.Content {
        let name = try atom()
        if matches(name, "CAPABILITY") { return .capabilities(try spacedAtoms()) }
        if matches(name, "ENABLED") { return .enabled(try spacedAtoms()) }
        if matches(name, "SEARCH") { return .search(try searchResult()) }
        if matches(name, "ESEARCH") { return .extendedSearch(try extendedSearch()) }
        if matches(name, "FLAGS") {
            try space()
            return .flags(try flags())
        }
        if matches(name, "LIST") {
            try space()
            return .list(try listedFolder())
        }
        if matches(name, "STATUS") {
            try space()
            return .folderStatus(try folderStatus())
        }
        return .other
    }

    /// Whether the response ends in text for people, where `{5}` doesn't announce a literal.
    static func isFreeText(_ bytes: ByteBuffer) -> Bool {
        var cursor = ResponseCursor(bytes: bytes, literals: [], limits: ResponseLimits())
        if cursor.skip(UInt8(ascii: "+")) { return true }
        do throws(ResponseError) {
            // A tagged reply is always a status.
            guard cursor.skip(UInt8(ascii: "*")) else { return true }
            try cursor.space()
            return cursor.condition(try cursor.atom()) != nil
        } catch { return false }
    }

    /// The message number of a `FETCH` response.
    static func fetchedNumber(_ bytes: ByteBuffer) -> UInt32? {
        var cursor = ResponseCursor(bytes: bytes, literals: [], limits: ResponseLimits())
        guard cursor.skip(UInt8(ascii: "*")) else { return nil }
        do throws(ResponseError) {
            try cursor.space()
            let number = try cursor.number32()
            try cursor.space()
            return cursor.matches(try cursor.atom(), "FETCH") ? number : nil
        } catch { return nil }
    }

    // MARK: Status

    private func condition(_ name: ByteView) -> Status.Condition? {
        if matches(name, "OK") { return .ok }
        if matches(name, "NO") { return .no }
        if matches(name, "BAD") { return .bad }
        if matches(name, "PREAUTH") { return .preauth }
        if matches(name, "BYE") { return .bye }
        return nil
    }

    /// Reads a status, or returns `nil` and stays where it was if this isn't one.
    private mutating func status() throws(ResponseError) -> Status? {
        let start = position
        guard !isDigit, let condition = condition(try atom()) else {
            position = start
            return nil
        }
        var status = Status(condition: condition, text: .empty)
        // Some servers send no text at all, not even the space.
        guard position < end else { return status }
        try space()
        if peek == UInt8(ascii: "[") {
            let bracket = position
            position += 1
            if let code = try? code() {
                status.code = code
            } else {
                position = bracket + 1
                status.code = .other
            }
            // Codes hold no `]`, except an unknown one with a quoted string, whose text is then cut.
            while position < end, bytes.byte(at: position) != UInt8(ascii: "]") { position += 1 }
            if position < end {
                position += 1
                _ = skip(UInt8(ascii: " "))
            } else {
                // No end, so it was text.
                position = bracket
                status.code = nil
            }
        }
        status.text = rest()
        return status
    }

    private mutating func code() throws(ResponseError) -> Status.Code {
        let name = try atom()
        if matches(name, "CAPABILITY") { return .capabilities(try spacedAtoms()) }
        if matches(name, "PERMANENTFLAGS") {
            try space()
            return .permanentFlags(try flags())
        }
        if matches(name, "UIDNEXT") { return .uidNext(try spacedNumber()) }
        if matches(name, "UIDVALIDITY") { return .uidValidity(try spacedNumber()) }
        if matches(name, "UNSEEN") { return .unseen(try spacedNumber()) }
        if matches(name, "APPENDUID") { return .appendUID(uidValidity: try spacedNumber(), uid: try spacedNumber()) }
        if matches(name, "COPYUID") {
            let uidValidity = try spacedNumber()
            try space()
            let source = try numberSet()
            try space()
            return .copyUID(uidValidity: uidValidity, from: source, to: try numberSet())
        }
        return Self.plainCodes.first { matches(name, $0.name) }?.code ?? .other
    }

    private static let plainCodes: [(name: StaticString, code: Status.Code)] = [
        ("ALERT", .alert), ("READ-ONLY", .readOnly), ("READ-WRITE", .readWrite), ("TRYCREATE", .tryCreate),
        ("UIDNOTSTICKY", .uidNotSticky), ("CLOSED", .closed), ("AUTHENTICATIONFAILED", .authenticationFailed),
        ("AUTHORIZATIONFAILED", .authorizationFailed), ("EXPIRED", .expired), ("PRIVACYREQUIRED", .privacyRequired),
        ("CONTACTADMIN", .contactAdmin), ("NOPERM", .noPermission), ("INUSE", .inUse), ("EXPUNGEISSUED", .expungeIssued),
        ("LIMIT", .limit), ("OVERQUOTA", .overQuota), ("NONEXISTENT", .nonexistent), ("ALREADYEXISTS", .alreadyExists),
        ("UNAVAILABLE", .unavailable), ("SERVERBUG", .serverBug), ("CLIENTBUG", .clientBug), ("CANNOT", .cannot),
        ("TOOBIG", .tooBig),
    ]

    // MARK: Folders and searches

    private mutating func listedFolder() throws(ResponseError) -> ListedFolder {
        let attributes = try flags()
        try space()
        var delimiter: UInt8?
        if let string = try nilOrString() {
            guard string.length == 1 else { throw .malformed }
            delimiter = bytes.byte(at: string.offset)
        }
        try space()
        let folder = ListedFolder(attributes: attributes, delimiter: delimiter, name: try atomOrString())
        // Extended items (RFC 5258), which this client doesn't ask for.
        if skip(UInt8(ascii: " ")) { try skipValue() }
        return folder
    }

    private mutating func folderStatus() throws(ResponseError) -> FolderStatus {
        var status = FolderStatus(name: try atomOrString())
        try space()
        try list { cursor throws(ResponseError) in
            let name = try cursor.atom()
            try cursor.space()
            if cursor.matches(name, "MESSAGES") {
                status.messages = try cursor.number()
            } else if cursor.matches(name, "UIDNEXT") {
                status.uidNext = try cursor.number()
            } else if cursor.matches(name, "UIDVALIDITY") {
                status.uidValidity = try cursor.number()
            } else if cursor.matches(name, "UNSEEN") {
                status.unseen = try cursor.number()
            } else {
                try cursor.skipValue()
            }
        }
        // Some servers end this with a space.
        _ = skip(UInt8(ascii: " "))
        return status
    }

    private mutating func searchResult() throws(ResponseError) -> [UInt32] {
        var numbers: [UInt32] = []
        while skip(UInt8(ascii: " ")), position < end {
            if peek == UInt8(ascii: "(") {
                // `(MODSEQ 123)` (RFC 7162).
                try skipValue()
            } else {
                guard numbers.count < limits.items else { throw .overLimit(.items) }
                numbers.append(try number32())
            }
        }
        return numbers
    }

    private mutating func extendedSearch() throws(ResponseError) -> ExtendedSearch {
        var result = ExtendedSearch()
        guard skip(UInt8(ascii: " ")) else { return result }
        if peek == UInt8(ascii: "(") {
            position += 1
            guard matches(try atom(), "TAG") else { throw .malformed }
            try space()
            result.tag = try atomOrString()
            guard skip(UInt8(ascii: ")")) else { throw .malformed }
            guard skip(UInt8(ascii: " ")) else { return result }
        }
        repeat {
            let name = try atom()
            if matches(name, "UID") {
                result.isUID = true
                continue
            }
            try space()
            if matches(name, "MIN") {
                result.min = try number32()
            } else if matches(name, "MAX") {
                result.max = try number32()
            } else if matches(name, "COUNT") {
                result.count = try number32()
            } else if matches(name, "ALL") {
                result.all = try numberSet()
            } else {
                try skipValue()
            }
        } while skip(UInt8(ascii: " "))
        return result
    }

    private mutating func numberSet() throws(ResponseError) -> [ClosedRange<UInt32>] {
        var ranges: [ClosedRange<UInt32>] = []
        repeat {
            guard ranges.count < limits.items else { throw .overLimit(.items) }
            let first = try number32()
            // The two ends can come in either order.
            let last = skip(UInt8(ascii: ":")) ? try number32() : first
            guard first > 0, last > 0 else { throw .malformed }
            ranges.append(min(first, last)...max(first, last))
        } while skip(UInt8(ascii: ","))
        return ranges
    }

    // MARK: Messages

    private mutating func fetch(_ number: UInt32) throws(ResponseError) -> FetchedMessage {
        var message = FetchedMessage(number: number)
        try list { cursor throws(ResponseError) in
            let name = cursor.fetchItemName()
            guard !name.isEmpty else { throw .malformed }
            if cursor.peek == UInt8(ascii: "["), cursor.matches(name, "BODY") {
                message.sections.append(try cursor.section())
                return
            }
            try cursor.space()
            if cursor.matches(name, "UID") {
                message.uid = try cursor.number32()
            } else if cursor.matches(name, "FLAGS") {
                message.flags = try cursor.flags()
            } else if cursor.matches(name, "INTERNALDATE") {
                message.internalDate = try cursor.nilOrString()
            } else if cursor.matches(name, "RFC822.SIZE") {
                message.size = try cursor.number()
            } else if cursor.matches(name, "ENVELOPE") {
                message.envelope = try cursor.readable { cursor throws(ResponseError) in try cursor.envelope() }
            } else if cursor.matches(name, "BODYSTRUCTURE") || cursor.matches(name, "BODY") {
                message.structure = try cursor.readable { cursor throws(ResponseError) in
                    var structure = BodyStructure()
                    try cursor.part(numbered: [], in: nil, isNested: false, to: &structure)
                    return structure
                }
            } else {
                try cursor.skipValue()
            }
        }
        return message
    }

    /// Reads one item. If it is malformed, skips it, so that the rest can still be read.
    private mutating func readable<Value>(
        _ read: (inout ResponseCursor) throws(ResponseError) -> Value
    ) throws(ResponseError) -> FetchedMessage.Item<Value> {
        let (start, literal, level) = (position, nextLiteral, depth)
        do throws(ResponseError) {
            return .value(try read(&self))
        } catch .malformed {
            (position, nextLiteral, depth) = (start, literal, level)
            try skipValue()
            return .unreadable
        }
    }

    /// An atom that stops before a `[`.
    private mutating func fetchItemName() -> ByteView {
        let start = position
        while let byte = peek, Self.isAtom(byte), byte != UInt8(ascii: "[") { position += 1 }
        return ByteView(offset: start, length: position - start)
    }

    private mutating func section() throws(ResponseError) -> FetchedMessage.Section {
        position += 1
        let start = position
        while let byte = peek, byte != UInt8(ascii: "]"), byte != 0x0D { position += 1 }
        let name = ByteView(offset: start, length: position - start)
        guard skip(UInt8(ascii: "]")) else { throw .malformed }
        var origin: UInt64?
        if skip(UInt8(ascii: "<")) {
            origin = try number()
            guard skip(UInt8(ascii: ">")) else { throw .malformed }
        }
        try space()
        if peek == UInt8(ascii: "{"), let literal = pendingLiteral, !literal.isKept {
            position = literal.offset
            nextLiteral += 1
            return .init(name: name, origin: origin, content: .handedOn(size: literal.size))
        }
        return .init(name: name, origin: origin, content: try nilOrString().map { .bytes($0) } ?? .missing)
    }

    private mutating func envelope() throws(ResponseError) -> Envelope {
        try open()
        let date = try nilOrString()
        try space()
        let subject = try nilOrString()
        var lists: [[Envelope.Address]] = []
        for _ in 0..<6 {
            try space()
            lists.append(try addresses())
        }
        try space()
        let inReplyTo = try nilOrString()
        try space()
        let messageID = try nilOrString()
        try close()
        return Envelope(
            date: date, subject: subject, from: lists[0], sender: lists[1], replyTo: lists[2], to: lists[3], cc: lists[4],
            bcc: lists[5], inReplyTo: inReplyTo, messageID: messageID)
    }

    private mutating func addresses() throws(ResponseError) -> [Envelope.Address] {
        if skipNil() { return [] }
        var addresses: [Envelope.Address] = []
        try open()
        while peek != UInt8(ascii: ")") {
            guard addresses.count < limits.items else { throw .overLimit(.items) }
            try open()
            let name = try nilOrString()
            try space()
            // The route, which is obsolete.
            _ = try nilOrString()
            try space()
            let mailbox = try nilOrString()
            try space()
            addresses.append(.init(name: name, mailbox: mailbox, host: try nilOrString()))
            try close()
            // RFC 3501 has no space between addresses, but some servers send one.
            _ = skip(UInt8(ascii: " "))
        }
        try close()
        return addresses
    }

    // MARK: Message parts

    /// Reads a part and the parts inside it.
    ///
    /// - Parameters:
    ///   - number: this part's own number, or for a whole message the number its parts start with.
    ///   - isNested: this part is one of the parts of a multipart, so `number` is its own.
    private mutating func part(
        numbered number: [Int], in parent: Int?, isNested: Bool, to structure: inout BodyStructure
    ) throws(ResponseError) {
        guard structure.parts.count < limits.items else { throw .overLimit(.items) }
        try open()
        let index = structure.parts.count

        if peek == UInt8(ascii: "(") {
            structure.parts.append(.init(number: number, parent: parent, subtype: .empty))
            var child = 1
            while peek == UInt8(ascii: "(") {
                try part(numbered: number + [child], in: index, isNested: true, to: &structure)
                child += 1
                // Some servers put a space between parts.
                if peek == UInt8(ascii: " "), position + 1 < end, bytes.byte(at: position + 1) == UInt8(ascii: "(") { position += 1 }
            }
            try space()
            structure.parts[index].subtype = try string()
            if skip(UInt8(ascii: " ")) {
                structure.parts[index].parameters = try parameters()
                try disposition(of: index, in: &structure)
            }
            try skipToClose()
            return
        }

        // A message that is one part has that part as number 1.
        var part = BodyStructure.Part(number: isNested ? number : number + [1], parent: parent, subtype: .empty)
        let type = try string()
        part.type = type
        try space()
        part.subtype = try string()
        try space()
        part.parameters = try parameters()
        try space()
        part.id = try nilOrString()
        try space()
        part.description = try nilOrString()
        try space()
        part.encoding = try nilOrString()
        try space()
        part.size = try number64OrNil()
        let isMessage = matches(type, "MESSAGE") && (matches(part.subtype, "RFC822") || matches(part.subtype, "GLOBAL"))
        structure.parts.append(part)
        // Some servers describe an attached message like any other file.
        if isMessage, peek == UInt8(ascii: " "), position + 1 < end, bytes.byte(at: position + 1) == UInt8(ascii: "(") {
            position += 1
            structure.parts[index].envelope = try envelope()
            try space()
            try self.part(numbered: structure.parts[index].number, in: index, isNested: false, to: &structure)
            try space()
            _ = try number64OrNil()
        } else if matches(type, "TEXT"), skip(UInt8(ascii: " ")) {
            _ = try number64OrNil()
        }
        if skip(UInt8(ascii: " ")) {
            // The MD5 of the content.
            _ = try nilOrString()
            try disposition(of: index, in: &structure)
        }
        try skipToClose()
    }

    private mutating func disposition(of index: Int, in structure: inout BodyStructure) throws(ResponseError) {
        guard skip(UInt8(ascii: " ")), !skipNil() else { return }
        try open()
        structure.parts[index].disposition = try string()
        try space()
        structure.parts[index].dispositionParameters = try parameters()
        try close()
    }

    private mutating func parameters() throws(ResponseError) -> [BodyStructure.Parameter] {
        if skipNil() { return [] }
        var parameters: [BodyStructure.Parameter] = []
        try list { cursor throws(ResponseError) in
            let name = try cursor.string()
            try cursor.space()
            parameters.append(.init(name: name, value: try cursor.nilOrString() ?? .empty))
        }
        return parameters
    }

    /// Skips extension data up to and including the end of the list.
    private mutating func skipToClose() throws(ResponseError) {
        while skip(UInt8(ascii: " ")) { try skipValue() }
        try close()
    }

    // MARK: Lists

    private mutating func open() throws(ResponseError) {
        guard skip(UInt8(ascii: "(")) else { throw .malformed }
        guard depth < limits.nesting else { throw .overLimit(.nesting) }
        depth += 1
    }

    private mutating func close() throws(ResponseError) {
        guard skip(UInt8(ascii: ")")) else { throw .malformed }
        depth -= 1
    }

    /// Reads `(a b c)`, calling `item` for each entry.
    private mutating func list(_ item: (inout ResponseCursor) throws(ResponseError) -> Void) throws(ResponseError) {
        try open()
        var count = 0
        if peek != UInt8(ascii: ")") {
            repeat {
                guard count < limits.items else { throw .overLimit(.items) }
                count += 1
                try item(&self)
            } while skip(UInt8(ascii: " "))
        }
        try close()
    }

    private mutating func flags() throws(ResponseError) -> [ByteView] {
        var flags: [ByteView] = []
        try list { cursor throws(ResponseError) in
            let start = cursor.position
            _ = cursor.skip(UInt8(ascii: "\\"))
            // `\*` means that new flags can be made.
            if !cursor.skip(UInt8(ascii: "*")) { _ = try cursor.atom() }
            flags.append(ByteView(offset: start, length: cursor.position - start))
        }
        return flags
    }

    private mutating func spacedAtoms() throws(ResponseError) -> [ByteView] {
        var atoms: [ByteView] = []
        while skip(UInt8(ascii: " ")), position < end, peek != UInt8(ascii: "]") {
            guard atoms.count < limits.items else { throw .overLimit(.items) }
            atoms.append(try atom())
        }
        return atoms
    }

    /// Skips one value of any kind, with everything inside it.
    private mutating func skipValue() throws(ResponseError) {
        let level = depth
        repeat {
            switch peek {
            case UInt8(ascii: "("):
                try open()
            case UInt8(ascii: ")"):
                guard depth > level else { throw .malformed }
                try close()
            case UInt8(ascii: " "):
                guard depth > level else { throw .malformed }
                position += 1
            case UInt8(ascii: "\""), UInt8(ascii: "{"):
                _ = try string()
            case UInt8(ascii: "\\"):
                position += 1
            default:
                // Longer than an atom: a set of numbers has `*`, for example.
                let start = position
                while let byte = peek, byte > 0x20, byte != UInt8(ascii: "("), byte != UInt8(ascii: ")"), byte != UInt8(ascii: "\"") {
                    position += 1
                }
                guard position > start else { throw .malformed }
            }
        } while depth > level
    }

    // MARK: Values

    /// A string, or `nil` for `NIL`.
    private mutating func nilOrString() throws(ResponseError) -> ByteView? {
        skipNil() ? nil : try string()
    }

    private mutating func skipNil() -> Bool {
        guard position + 3 <= end, ByteView(offset: position, length: 3).equalsCaseInsensitive("NIL", in: bytes) else { return false }
        guard position + 3 == end || !Self.isAtom(bytes.byte(at: position + 3)) else { return false }
        position += 3
        return true
    }

    private mutating func atomOrString() throws(ResponseError) -> ByteView {
        if peek == UInt8(ascii: "\"") || peek == UInt8(ascii: "{") { return try string() }
        // Unlike an atom, this may have a `]`, and folder names from some servers have other marks.
        let start = position
        while let byte = peek, byte > 0x20, byte != UInt8(ascii: "("), byte != UInt8(ascii: ")"), byte != UInt8(ascii: "\""), byte != 0x7F {
            position += 1
        }
        guard position > start else { throw .malformed }
        return ByteView(offset: start, length: position - start)
    }

    /// The next literal, if the position is at its size.
    private var pendingLiteral: Literal? {
        guard nextLiteral < literals.count else { return nil }
        let literal = literals[nextLiteral]
        // The size, its brackets and the line end.
        var index = position + 1
        while index < end, Self.isDigit(bytes.byte(at: index)) { index += 1 }
        return index + 3 == literal.offset ? literal : nil
    }

    private mutating func string() throws(ResponseError) -> ByteView {
        if peek == UInt8(ascii: "{") {
            guard let literal = pendingLiteral, literal.isKept else { throw .malformed }
            nextLiteral += 1
            position = literal.offset + literal.size
            return ByteView(offset: literal.offset, length: literal.size)
        }
        guard skip(UInt8(ascii: "\"")) else { throw .malformed }
        let start = position
        var hasEscape = false
        while true {
            // A line end here means that a literal's size was inside the quotes.
            guard let byte = peek, byte != 0x0D else { throw .malformed }
            position += 1
            if byte == UInt8(ascii: "\"") { break }
            if byte == UInt8(ascii: "\\") {
                guard peek != nil else { throw .malformed }
                position += 1
                hasEscape = true
            }
        }
        let raw = ByteView(offset: start, length: position - 1 - start)
        guard hasEscape else { return raw }
        let copy = bytes.writerIndex
        var index = raw.offset
        while index < raw.endOffset {
            if bytes.byte(at: index) == UInt8(ascii: "\\") { index += 1 }
            bytes.append(bytes.byte(at: index))
            index += 1
        }
        return ByteView(offset: copy, length: bytes.writerIndex - copy)
    }

    private mutating func atom() throws(ResponseError) -> ByteView {
        let start = position
        while let byte = peek, Self.isAtom(byte) { position += 1 }
        guard position > start else { throw .malformed }
        return ByteView(offset: start, length: position - start)
    }

    private mutating func number() throws(ResponseError) -> UInt64 {
        let start = position
        while isDigit { position += 1 }
        let digits = ByteView(offset: start, length: position - start)
        guard !digits.isEmpty, let value = digits.decimalValue(in: bytes) else { throw .malformed }
        return value
    }

    private mutating func number32() throws(ResponseError) -> UInt32 {
        guard let value = UInt32(exactly: try number()) else { throw .malformed }
        return value
    }

    private mutating func spacedNumber() throws(ResponseError) -> UInt32 {
        try space()
        return try number32()
    }

    /// Some servers send `NIL` for a size they don't know.
    private mutating func number64OrNil() throws(ResponseError) -> UInt64 { skipNil() ? 0 : try number() }

    // MARK: Bytes

    private var peek: UInt8? { position < end ? bytes.byte(at: position) : nil }
    private var isDigit: Bool { peek.map(Self.isDigit) ?? false }

    private mutating func skip(_ byte: UInt8) -> Bool {
        guard peek == byte else { return false }
        position += 1
        return true
    }

    private mutating func space() throws(ResponseError) {
        guard skip(UInt8(ascii: " ")) else { throw .malformed }
    }

    private mutating func rest() -> ByteView {
        defer { position = end }
        return ByteView(offset: position, length: end - position)
    }

    private func matches(_ view: ByteView, _ name: StaticString) -> Bool { view.equalsCaseInsensitive(name, in: bytes) }

    static func isDigit(_ byte: UInt8) -> Bool { byte >= 0x30 && byte <= 0x39 }

    /// Bytes above ASCII are allowed, because servers send them in names.
    private static func isAtom(_ byte: UInt8) -> Bool {
        switch byte {
        case 0...0x20, 0x7F, UInt8(ascii: "("), UInt8(ascii: ")"), UInt8(ascii: "{"), UInt8(ascii: "%"), UInt8(ascii: "*"),
             UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "]"): false
        default: true
        }
    }
}
