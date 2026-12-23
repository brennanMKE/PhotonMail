import HTTPCore

/// Writes header fields, folding them between pieces that must stay whole.
///
/// The only code that puts text in a header. Every piece passes ``add(_:limit:)``, which refuses
/// control characters, so a value can't end its line even if a check before it is missing.
struct HeaderWriter {
    /// Longest line without its CRLF, where folding allows it (RFC 5322 section 2.1.1).
    static let lineLength = 78
    /// The same for a line with encoded words, and the longest encoded word (RFC 2047 section 2).
    private static let encodedLineLength = 76
    private static let encodedWordLength = 75
    /// `=?UTF-8?B?` and `?=`.
    private static let encodedWordOverhead = 12
    /// Longest ASCII name written in quotes. A longer one becomes encoded words, which can be folded.
    private static let quotedNameLength = 60

    private(set) var bytes = ByteBuffer()
    private var column = 0
    private var isFirstPiece = true

    // MARK: Fields

    mutating func startField(_ name: StaticString) {
        bytes.append(name)
        bytes.append(0x3A)
        column = name.utf8CodeUnitCount + 1
        isFirstPiece = true
    }

    /// Ends a field, or the header when no field was started.
    mutating func endLine() { bytes.append("\r\n") }

    /// Adds a space and `piece`, on a new line if this one would be longer than `limit`. The first
    /// piece stays with the field's name, because some software misreads an empty first line.
    mutating func add(_ piece: some Collection<UInt8>, limit: Int = lineLength) throws(MessageError) {
        guard piece.allSatisfy({ $0 >= 0x20 && $0 != 0x7F }) else { throw .lineBreakOrNUL(.header) }
        if !isFirstPiece, column + 1 + piece.count > limit {
            bytes.append("\r\n")
            column = 0
        }
        isFirstPiece = false
        bytes.append(0x20)
        bytes.append(contentsOf: piece)
        column += 1 + piece.count
    }

    mutating func field(_ name: StaticString, _ pieces: [String]) throws(MessageError) {
        startField(name)
        for piece in pieces { try add(piece.utf8) }
        endLine()
    }

    // MARK: Values

    mutating func date(_ secondsSinceEpoch: Int64) throws(MessageError) {
        var date = ByteBuffer()
        IMFFixdate.append(secondsSinceEpoch: secondsSinceEpoch, to: &date)
        // HTTP ends its dates in `GMT`, which is obsolete in mail (RFC 5322 section 4.3).
        let text = date.readableView.string(in: date).dropLast(3) + "+0000"
        startField("Date")
        try add(text.utf8)
        endLine()
    }

    /// Written as it is if it is ASCII and every reader will give the same text back, or else as
    /// encoded words.
    mutating func subject(_ text: String) throws(MessageError) {
        startField("Subject")
        let words = text.utf8.split(separator: 0x20, omittingEmptySubsequences: false)
        let longest = Self.lineLength - "Subject: ".utf8.count
        // An empty word means a space at an end, where it would be lost, or several together.
        if Self.isPlain(text), words.allSatisfy({ !$0.isEmpty && $0.count <= longest }) {
            for word in words { try add(word) }
        } else if !text.isEmpty {
            try encodedWords(text)
        }
        endLine()
    }

    /// Writes nothing if there are no mailboxes: an empty address field is not allowed.
    mutating func mailboxes(_ name: StaticString, _ mailboxes: [OutgoingMailbox]) throws(MessageError) {
        guard !mailboxes.isEmpty else { return }
        startField(name)
        for (index, mailbox) in mailboxes.enumerated() {
            var address = Array(mailbox.address.description.utf8)
            if let name = mailbox.name {
                if Self.isPlain(name), name.utf8.count <= Self.quotedNameLength {
                    try add([0x22] + name.utf8.flatMap { $0 == 0x22 || $0 == 0x5C ? [0x5C, $0] : [$0] } + [0x22])
                } else {
                    try encodedWords(name)
                }
                address = [0x3C] + address + [0x3E]
            }
            if index < mailboxes.count - 1 { address.append(0x2C) }
            try add(address)
        }
        endLine()
    }

    /// `Content-Disposition` with the file name, quoted or by RFC 2231.
    mutating func attachmentDisposition(name: String) throws(MessageError) {
        startField("Content-Disposition")
        try add("attachment;".utf8)
        // `=` is always percent-encoded, so that no name can contain a boundary.
        if Self.isPlain(name), !name.utf8.contains(0x3D), name.utf8.count <= Self.quotedNameLength {
            try add("filename=\"\(name)\"".utf8)   // a safe name has no quotes or backslashes
        } else {
            try extendedName(name)
        }
        endLine()
    }

    /// Printable ASCII without the start of an encoded word, which readers would decode.
    private static func isPlain(_ text: String) -> Bool {
        var previous: UInt8 = 0
        for byte in text.utf8 {
            if byte < 0x20 || byte > 0x7E || previous == 0x3D && byte == 0x3F { return false }
            previous = byte
        }
        return true
    }

    /// RFC 2047, in UTF-8 and base64. A character is never split between words.
    private mutating func encodedWords(_ text: String) throws(MessageError) {
        var rest = text.unicodeScalars[...]
        while !rest.isEmpty {
            var room = Self.encodedLineLength - column - 1
            // Too little for one character, which needs up to 8 of base64: `add` starts a new line.
            if room < Self.encodedWordOverhead + 8 { room = Self.encodedWordLength }
            let limit = (min(room, Self.encodedWordLength) - Self.encodedWordOverhead) / 4 * 3
            var content: [UInt8] = []
            while let scalar = rest.first, content.count + UTF8.width(scalar) <= limit {
                content += Array(String(scalar).utf8)
                rest.removeFirst()
            }
            // At most 45 bytes, which the encoder puts on one line.
            var word = ByteBuffer("=?UTF-8?B?")
            Base64Encoder.encode(content, into: &word)
            word.append("?=")
            try add(word.withReadableSpan { span in span.indices.map { span[$0] } }, limit: Self.encodedLineLength)
        }
    }

    /// RFC 2231, in as many sections as needed. A character is never split between sections.
    private mutating func extendedName(_ name: String) throws(MessageError) {
        let characters = name.unicodeScalars.map { Self.percentEncoded(String($0).utf8) }
        let whole = characters.reduce(0) { $0 + $1.count }
        if 1 + "filename*=UTF-8''".utf8.count + whole <= Self.lineLength {
            return try add(Array("filename*=UTF-8''".utf8) + characters.joined())
        }
        var section = 0
        var index = 0
        while index < characters.count {
            var piece = Array("filename*\(section)*=".utf8)
            if section == 0 { piece += Array("UTF-8''".utf8) }
            // One for the space and one for the semicolon.
            while index < characters.count, piece.count + characters[index].count <= Self.lineLength - 2 {
                piece += characters[index]
                index += 1
            }
            if index < characters.count { piece.append(0x3B) }
            try add(piece)
            section += 1
        }
    }

    private static func percentEncoded(_ bytes: String.UTF8View) -> [UInt8] {
        let digits = Array("0123456789ABCDEF".utf8)
        return bytes.flatMap { byte -> [UInt8] in
            switch byte {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x2E, 0x5F: [byte]
            default: [0x25, digits[Int(byte >> 4)], digits[Int(byte & 15)]]
            }
        }
    }
}
