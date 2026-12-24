/// Why a value can't be part of a command. Holds no text from the value.
package enum CommandValueError: Error, Sendable, Equatable {
    case empty
    /// CR, LF or NUL.
    case lineBreakOrNUL
    case malformed
    case tooLong(limit: Int)
    case tooMany(limit: Int)
    case tooDeep(limit: Int)
}

/// The name and password of a mail account. Printing it, also inside something else, shows neither.
///
/// It is here because IMAP and SMTP both log in with it, and code for agents can't import this module.
package struct Credentials: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    package static let limit = 1000

    package let user: String
    package let password: String

    package init(user: String, password: String) throws(CommandValueError) {
        for text in [user, password] {
            guard !text.isEmpty else { throw .empty }
            guard !text.utf8.contains(where: { $0 == 0 || $0 == 0x0A || $0 == 0x0D }) else { throw .lineBreakOrNUL }
            guard text.utf8.count <= Self.limit else { throw .tooLong(limit: Self.limit) }
        }
        self.user = user
        self.password = password
    }

    /// The answer for SASL `PLAIN` (RFC 4616), in base64. As secret as the password.
    package var plainResponse: [UInt8] {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)
        let bytes = [0] + Array(user.utf8) + [0] + Array(password.utf8)
        var output: [UInt8] = []
        for start in stride(from: 0, to: bytes.count, by: 3) {
            let group = bytes[start..<min(start + 3, bytes.count)]
            var bits: UInt32 = 0
            for byte in group { bits = bits << 8 | UInt32(byte) }
            bits <<= UInt32(8 * (3 - group.count))
            for index in 0..<4 {
                output.append(index <= group.count ? alphabet[Int(bits >> UInt32(18 - 6 * index)) & 63] : 0x3D)
            }
        }
        return output
    }

    package var description: String { "Credentials(hidden)" }
    package var debugDescription: String { description }
    package var customMirror: Mirror { Mirror(self, children: [:]) }
}
