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
        var words = SIMD8<UInt32>()
        var count = 0
        for byte in text.utf8 {
            let digit: UInt8
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): digit = byte - UInt8(ascii: "0")
            case UInt8(ascii: "a")...UInt8(ascii: "f"): digit = byte - UInt8(ascii: "a") + 10
            default: return nil
            }
            guard count < 64 else { return nil }
            words[count / 8] = words[count / 8] << 4 | UInt32(digit)
            count += 1
        }
        guard count == 64 else { return nil }
        self.words = words
    }

    package var description: String {
        let digits = Array("0123456789abcdef".utf8)
        return String(decoding: SHA256.bytes(words).flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] }, as: UTF8.self)
    }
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
