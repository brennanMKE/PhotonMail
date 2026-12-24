import MailCore

/// HMAC-SHA256 (RFC 2104), for operation IDs.
struct HMACSHA256: Sendable {
    /// The hash states after the key's block, so the key itself isn't kept.
    private let inner: SIMD8<UInt32>
    private let outer: SIMD8<UInt32>

    init(key: [UInt8]) {
        var block = key.count > 64 ? SHA256.bytes(SHA256.digest(key)) : key
        block += [UInt8](repeating: 0, count: 64 - block.count)
        inner = SHA256.compress(block.map { $0 ^ 0x36 }, at: 0, into: SHA256.initial)
        outer = SHA256.compress(block.map { $0 ^ 0x5c }, at: 0, into: SHA256.initial)
    }

    /// The code as eight big-endian words.
    func code(for message: [UInt8]) -> SIMD8<UInt32> {
        let digest = SHA256.digest(message, continuing: inner, after: 64)
        return SHA256.digest(SHA256.bytes(digest), continuing: outer, after: 64)
    }
}
