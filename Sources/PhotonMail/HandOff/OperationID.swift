import MailCore

/// Names one accepted command. Agents use it to match events and to fetch the result.
///
/// 256 bits, either random or an HMAC, so it can't be guessed.
package struct OperationID: Hashable, Sendable, CustomStringConvertible {
    private let words: SIMD8<UInt32>

    init(words: SIMD8<UInt32>) { self.words = words }

    /// An ID for a command without a key.
    static func random() -> OperationID {
        // Swift's default generator is the system's secure one.
        OperationID(words: .random(in: 0 ... .max))
    }

    /// Reads the form that ``description`` writes: 64 lowercase hexadecimal digits.
    package init?(_ text: some StringProtocol) {
        guard let words = SHA256.words(hex: text.utf8) else { return nil }
        self.words = words
    }

    package var description: String { SHA256.hex(words) }
}

/// The server's secret for operation IDs. Keep it across restarts, so a repeated key gives the
/// same ID.
package struct OperationSecret: Sendable {
    private let hmac: HMACSHA256

    /// Returns `nil` for fewer than 32 bytes. They must come from a secure random source.
    package init?(_ bytes: [UInt8]) {
        guard bytes.count >= 32 else { return nil }
        hmac = HMACSHA256(key: bytes)
    }

    /// One for this run only. That is enough while results are only in memory. The ledger (M5) needs one
    /// that is kept.
    static func random() -> OperationSecret {
        // Swift's default generator is the system's secure one.
        OperationSecret(randomBytes: (0..<32).map { _ in .random(in: 0 ... .max) })
    }

    private init(randomBytes: [UInt8]) { hmac = HMACSHA256(key: randomBytes) }

    func operationID(agent: AgentID, key: String, account: AccountID) -> OperationID {
        var message = Array("photonmail operation 1".utf8)
        for field in [account.name, agent.name, key] {
            // The length keeps ("ab", "c") apart from ("a", "bc").
            let bytes = Array(field.utf8)
            for shift in stride(from: 56, through: 0, by: -8) {
                message.append(UInt8(truncatingIfNeeded: UInt64(bytes.count) >> UInt64(shift)))
            }
            message += bytes
        }
        return OperationID(words: hmac.code(for: message))
    }
}
