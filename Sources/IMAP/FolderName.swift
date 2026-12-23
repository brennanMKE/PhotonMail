package import HTTPCore

/// The name of a folder, as the server writes it.
///
/// IMAP4rev1 servers write names in modified UTF-7 (RFC 3501 section 5.1.3), and in UTF-8 once
/// `UTF8=ACCEPT` is enabled.
package struct FolderName: Sendable, Hashable {
    package enum Encoding: Sendable, Hashable { case modifiedUTF7, utf8 }

    package static let limit = 1000

    /// The bytes to send.
    let bytes: [UInt8]
    /// The name for people and for roles. `nil` if the bytes aren't a proper name. Two folders never
    /// have the same text, so a folder can't pass for another one. Compare its `utf8`: Swift takes strings
    /// for equal when only their Unicode normalization differs.
    package let text: String?

    /// A name from a server's response.
    package init(_ view: ByteView, in buffer: ByteBuffer, encoding: Encoding) throws(CommandValueError) {
        let bytes = buffer.withSpan(of: view) { span in span.indices.map { span[$0] } }
        guard bytes.count <= Self.limit else { throw .tooLong(limit: Self.limit) }
        guard !bytes.isEmpty else { throw .empty }
        // Only a literal can hold these.
        guard !bytes.contains(where: { $0 == 0 || $0 == 0x0A || $0 == 0x0D }) else { throw .lineBreakOrNUL }
        let name = Self.isInbox(bytes) ? Array("INBOX".utf8) : bytes
        self.bytes = name
        switch encoding {
        case .utf8:
            text = String(validating: name, as: UTF8.self)
        case .modifiedUTF7:
            // Several byte strings can decode to one text. Only the proper one counts.
            text = ModifiedUTF7.decode(name).flatMap { ModifiedUTF7.encode($0) == name ? $0 : nil }
        }
    }

    /// A name from people or a configuration.
    package init(_ text: String, encoding: Encoding) throws(CommandValueError) {
        guard !text.isEmpty else { throw .empty }
        try checkText(text, limit: Self.limit)
        let bytes = encoding == .utf8 ? Array(text.utf8) : ModifiedUTF7.encode(text)
        guard bytes.count <= Self.limit else { throw .tooLong(limit: Self.limit) }
        self.bytes = Self.isInbox(bytes) ? Array("INBOX".utf8) : bytes
        self.text = Self.isInbox(bytes) ? "INBOX" : text
    }

    /// `INBOX` is the one name where case doesn't matter.
    private static func isInbox(_ bytes: [UInt8]) -> Bool {
        bytes.count == 5 && bytes.map { $0 & 0xDF } == Array("INBOX".utf8)
    }
}

/// Base64 of bits, with the two alphabets that IMAP needs.
struct Base64Bits {
    private static let standard = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)
    /// Of modified UTF-7: `/` separates folders on many servers.
    private static let folder = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+,".utf8)

    /// Without padding.
    static func encode(_ bytes: [UInt8], forFolder: Bool = false) -> [UInt8] {
        let alphabet = forFolder ? folder : standard
        var output: [UInt8] = []
        var bits: UInt32 = 0
        var count = 0
        for byte in bytes {
            bits = bits << 8 | UInt32(byte)
            count += 8
            while count >= 6 {
                count -= 6
                output.append(alphabet[Int(bits >> UInt32(count)) & 63])
            }
        }
        if count > 0 { output.append(alphabet[Int(bits << UInt32(6 - count)) & 63]) }
        return output
    }

    static func decodeFolder(_ characters: ArraySlice<UInt8>) -> [UInt8]? {
        var output: [UInt8] = []
        var bits: UInt32 = 0
        var count = 0
        for character in characters {
            guard let value = folder.firstIndex(of: character) else { return nil }
            bits = bits << 6 | UInt32(value)
            count += 6
            if count >= 8 {
                count -= 8
                output.append(UInt8(truncatingIfNeeded: bits >> UInt32(count)))
            }
        }
        return output
    }
}

/// RFC 3501 section 5.1.3: printable ASCII stays, `&` is `&-`, and the rest is UTF-16 in base64
/// between `&` and `-`.
enum ModifiedUTF7 {
    static func encode(_ text: String) -> [UInt8] {
        var output: [UInt8] = []
        var pending: [UInt8] = []
        func flush() {
            guard !pending.isEmpty else { return }
            output += [0x26] + Base64Bits.encode(pending, forFolder: true) + [0x2D]
            pending = []
        }
        for unit in text.utf16 {
            if unit >= 0x20, unit <= 0x7E {
                flush()
                output += unit == 0x26 ? [0x26, 0x2D] : [UInt8(unit)]
            } else {
                pending += [UInt8(unit >> 8), UInt8(unit & 0xFF)]
            }
        }
        flush()
        return output
    }

    static func decode(_ bytes: [UInt8]) -> String? {
        var units: [UInt16] = []
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            guard byte >= 0x20, byte <= 0x7E else { return nil }
            guard byte == 0x26 else {
                units.append(UInt16(byte))
                continue
            }
            guard let end = bytes[index...].firstIndex(of: 0x2D) else { return nil }
            if end == index {
                units.append(0x26)
            } else {
                guard let decoded = Base64Bits.decodeFolder(bytes[index..<end]), decoded.count % 2 == 0 else { return nil }
                for pair in stride(from: 0, to: decoded.count, by: 2) {
                    units.append(UInt16(decoded[pair]) << 8 | UInt16(decoded[pair + 1]))
                }
            }
            index = end + 1
        }
        return String(validating: units, as: UTF16.self)
    }
}
