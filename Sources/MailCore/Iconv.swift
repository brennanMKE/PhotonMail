import HTTPCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The system's `iconv`, converting to UTF-8. The only C code and unsafe pointers in MailCore.
///
/// It can't be copied, because the C object holds the state of one conversion. `@unchecked
/// Sendable` is sound for that reason: only one owner can use the object at a time.
package struct Iconv: ~Copyable, @unchecked Sendable {
    enum Stop: Sendable {
        /// All input was used.
        case inputUsed
        case outputFull
        /// The input ends within a character, which was not used.
        case incompleteCharacter
        case invalidCharacter
    }

    static let longestName = 64

    private let handle: iconv_t

    /// Returns `nil` when the system doesn't know the character set `name`.
    init?(name: [UInt8]) {
        // The name comes from the message. `/` would add options in glibc, and an empty name,
        // `char` and `wchar_t` depend on the machine. musl compares only letters and digits, so
        // `wchar-t` is the same to it.
        let isPlain = name.allSatisfy { byte in
            switch byte {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: true            // digits and letters
            case 0x2B, 0x2D, 0x2E, 0x3A, 0x5F, 0x28, 0x29: true         // + - . : _ ( )
            default: false
            }
        }
        let letters = name.map(ASCII.lowercased).filter { (0x30...0x39).contains($0) || (0x61...0x7A).contains($0) }
        guard isPlain, !letters.isEmpty, name.count <= Self.longestName,
              letters != Array("char".utf8), letters != Array("wchart".utf8) else { return nil }
        let opened = iconv_open("UTF-8", name.map { CChar(bitPattern: $0) } + [0])
        guard let opened, Int(bitPattern: opened) != -1 else { return nil }
        handle = opened
    }

    deinit { iconv_close(handle) }

    /// Converts `input` from `start` on, writing from the beginning of `output`.
    mutating func convert(
        _ input: inout [UInt8], from start: Int, into output: inout [UInt8]
    ) -> (used: Int, written: Int, stop: Stop) {
        precondition(start >= 0 && start <= input.count, "Iconv input out of range")
        return input.withUnsafeMutableBytes { input in
            output.withUnsafeMutableBytes { output in
                let source = UnsafeMutableRawBufferPointer(rebasing: input[start...])
                var next = source.bindMemory(to: CChar.self).baseAddress
                var unused = source.count
                var free = output.bindMemory(to: CChar.self).baseAddress
                var room = output.count
                let result = iconv(handle, &next, &unused, &free, &room)
                let error = errno
                let stop: Stop = if result != -1 {
                    .inputUsed
                } else {
                    switch error {
                    case E2BIG: .outputFull
                    case EINVAL: .incompleteCharacter
                    default: .invalidCharacter
                    }
                }
                return (source.count - unused, output.count - room, stop)
            }
        }
    }

    /// Writes what the library held back, and returns the number of bytes.
    mutating func finish(into output: inout [UInt8]) -> Int {
        output.withUnsafeMutableBytes { output in
            var free = output.bindMemory(to: CChar.self).baseAddress
            var room = output.count
            _ = iconv(handle, nil, nil, &free, &room)
            return output.count - room
        }
    }
}
