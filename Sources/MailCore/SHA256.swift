/// SHA-256 (FIPS 180-4), for operation IDs and agent tokens.
///
/// Written here so macOS and Linux run the same code with no system library. PhotonHTTP has an
/// implementation, but doesn't export it. The input is a few dozen bytes, so speed doesn't matter.
///
/// It is in this target only because it is the one that everything else can use.
package enum SHA256 {
    package static let initial = SIMD8<UInt32>(
        0x6a09_e667, 0xbb67_ae85, 0x3c6e_f372, 0xa54f_f53a, 0x510e_527f, 0x9b05_688c, 0x1f83_d9ab, 0x5be0_cd19)

    private static let constants: [UInt32] = [
        0x428a_2f98, 0x7137_4491, 0xb5c0_fbcf, 0xe9b5_dba5, 0x3956_c25b, 0x59f1_11f1, 0x923f_82a4, 0xab1c_5ed5,
        0xd807_aa98, 0x1283_5b01, 0x2431_85be, 0x550c_7dc3, 0x72be_5d74, 0x80de_b1fe, 0x9bdc_06a7, 0xc19b_f174,
        0xe49b_69c1, 0xefbe_4786, 0x0fc1_9dc6, 0x240c_a1cc, 0x2de9_2c6f, 0x4a74_84aa, 0x5cb0_a9dc, 0x76f9_88da,
        0x983e_5152, 0xa831_c66d, 0xb003_27c8, 0xbf59_7fc7, 0xc6e0_0bf3, 0xd5a7_9147, 0x06ca_6351, 0x1429_2967,
        0x27b7_0a85, 0x2e1b_2138, 0x4d2c_6dfc, 0x5338_0d13, 0x650a_7354, 0x766a_0abb, 0x81c2_c92e, 0x9272_2c85,
        0xa2bf_e8a1, 0xa81a_664b, 0xc24b_8b70, 0xc76c_51a3, 0xd192_e819, 0xd699_0624, 0xf40e_3585, 0x106a_a070,
        0x19a4_c116, 0x1e37_6c08, 0x2748_774c, 0x34b0_bcb5, 0x391c_0cb3, 0x4ed8_aa4a, 0x5b9c_ca4f, 0x682e_6ff3,
        0x748f_82ee, 0x78a5_636f, 0x84c8_7814, 0x8cc7_0208, 0x90be_fffa, 0xa450_6ceb, 0xbef9_a3f7, 0xc671_78f2,
    ]

    /// Hashes `message`. `state` and `count` continue a hash that already took `count` bytes, a
    /// multiple of 64.
    package static func digest(_ message: [UInt8], continuing state: SIMD8<UInt32> = initial, after count: Int = 0) -> SIMD8<UInt32> {
        var padded = message
        padded.append(0x80)
        padded += [UInt8](repeating: 0, count: (120 - padded.count % 64) % 64)
        let bits = UInt64(count + message.count) * 8
        for shift in stride(from: 56, through: 0, by: -8) { padded.append(UInt8(truncatingIfNeeded: bits >> UInt64(shift))) }
        return stride(from: 0, to: padded.count, by: 64).reduce(state) { compress(padded, at: $1, into: $0) }
    }

    package static func bytes(_ words: SIMD8<UInt32>) -> [UInt8] {
        words.indices.flatMap { index in
            [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: words[index] >> UInt32($0)) }
        }
    }

    /// 64 lowercase hexadecimal digits.
    package static func hex(_ words: SIMD8<UInt32>) -> String {
        let digits = Array("0123456789abcdef".utf8)
        return String(decoding: bytes(words).flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] }, as: UTF8.self)
    }

    /// Reads exactly what ``hex(_:)`` writes.
    package static func words(hex text: some Sequence<UInt8>) -> SIMD8<UInt32>? {
        var words = SIMD8<UInt32>()
        var count = 0
        for byte in text {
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
        return count == 64 ? words : nil
    }

    /// Takes in the 64 bytes at `start`.
    package static func compress(_ bytes: [UInt8], at start: Int, into state: SIMD8<UInt32>) -> SIMD8<UInt32> {
        // The last 16 words of the message schedule, as a ring.
        var words = SIMD16<UInt32>()
        for i in 0..<64 { words[i / 4] = words[i / 4] << 8 | UInt32(bytes[start + i]) }
        var (a, b, c, d) = (state[0], state[1], state[2], state[3])
        var (e, f, g, h) = (state[4], state[5], state[6], state[7])
        for i in 0..<64 {
            if i >= 16 {
                let w15 = words[(i - 15) % 16], w2 = words[(i - 2) % 16]
                let s0 = rotate(w15, 7) ^ rotate(w15, 18) ^ (w15 >> 3)
                let s1 = rotate(w2, 17) ^ rotate(w2, 19) ^ (w2 >> 10)
                words[i % 16] = words[i % 16] &+ s0 &+ words[(i - 7) % 16] &+ s1
            }
            let s1 = rotate(e, 6) ^ rotate(e, 11) ^ rotate(e, 25)
            let t1 = h &+ s1 &+ ((e & f) ^ (~e & g)) &+ constants[i] &+ words[i % 16]
            let s0 = rotate(a, 2) ^ rotate(a, 13) ^ rotate(a, 22)
            let t2 = s0 &+ ((a & b) ^ (a & c) ^ (b & c))
            (h, g, f, e, d, c, b, a) = (g, f, e, d &+ t1, c, b, a, t1 &+ t2)
        }
        return state &+ SIMD8(a, b, c, d, e, f, g, h)
    }

    private static func rotate(_ x: UInt32, _ n: UInt32) -> UInt32 { x >> n | x << (32 - n) }
}
