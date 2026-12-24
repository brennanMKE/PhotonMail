import MailCore

/// The secret that an agent shows with every request. It names the agent and nothing else.
///
/// The text is `pmail_` and 64 lowercase hexadecimal digits: 256 bits from the system's secure
/// generator. The prefix lets tools find leaked tokens. With a fixed length and only these digits,
/// anything malformed is refused before it is hashed.
///
/// Only ``reveal()`` gives the text. Printing, interpolating or dumping a token shows that there is
/// one, not what it is.
package struct AgentToken: Sendable {
    package static let prefix = "pmail_"
    static let length = prefix.utf8.count + 64

    private let text: [UInt8]

    /// A new token.
    package static func random() -> AgentToken {
        var system = SystemRandomNumberGenerator()
        return AgentToken(words: .random(in: 0 ... .max, using: &system))
    }

    private init(words: SIMD8<UInt32>) { text = Array((Self.prefix + SHA256.hex(words)).utf8) }

    /// Returns `nil` unless `text` is exactly one token.
    package init?(_ text: Span<UInt8>) {
        guard text.count == Self.length else { return nil }
        let bytes = text.indices.map { text[$0] }
        guard bytes.starts(with: Self.prefix.utf8),
            SHA256.words(hex: bytes.dropFirst(Self.prefix.utf8.count)) != nil
        else { return nil }
        self.text = bytes
    }

    /// Reads the value of an `Authorization` header: `Bearer`, in any case, spaces and a token
    /// (RFC 6750 section 2.1).
    init?(authorization value: Span<UInt8>) {
        let scheme = Array("bearer".utf8)
        guard value.count > scheme.count else { return nil }
        for index in scheme.indices where value[index] | 0x20 != scheme[index] { return nil }
        var start = scheme.count
        while start < value.count, value[start] == 0x20 { start += 1 }
        guard start > scheme.count else { return nil }
        self.init(value.extracting(start..<value.count))
    }

    /// The token itself, to give to its agent once. Never log it or put it in an error.
    package func reveal() -> String { String(decoding: text, as: UTF8.self) }

    /// What is stored instead of the token.
    package var hash: TokenHash { TokenHash(words: SHA256.digest(text)) }
}

extension AgentToken: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    package var description: String { "AgentToken(hidden)" }
    package var debugDescription: String { description }
    package var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// The SHA-256 of a token's text, as `shasum -a 256` prints it.
///
/// A slow or salted password hash would add nothing. Those protect secrets that people choose, by
/// making each guess expensive. A token has 256 random bits, so guessing is hopeless at any speed,
/// and no two tokens are the same.
package struct TokenHash: Hashable, Sendable, CustomStringConvertible {
    let words: SIMD8<UInt32>

    init(words: SIMD8<UInt32>) { self.words = words }

    /// Reads what ``description`` writes: 64 lowercase hexadecimal digits.
    package init?(_ text: String) {
        guard let words = SHA256.words(hex: text.utf8) else { return nil }
        self.words = words
    }

    package var description: String { SHA256.hex(words) }
}

/// What PhotonMail keeps of a token: three short texts, and no secret.
package struct StoredToken: Hashable, Sendable {
    /// Whose token it is, and the name that the owner knows it by.
    package let agent: Agent
    package let hash: TokenHash

    package init(agent: Agent, hash: TokenHash) {
        self.agent = agent
        self.hash = hash
    }
}
