/// Checks that a parser gives the same result however its input is cut into pieces.
///
/// Network data can be cut anywhere, and parsers often break at the cuts.
package enum SplitCheck {
    /// Which run disagreed.
    package enum Cut: Sendable, Equatable {
        /// The whole input at once, compared with a reference parser.
        case whole
        /// Two pieces, the second starting at this offset.
        case at(Int)
        /// One byte per piece.
        case everyByte
    }

    /// The first disagreement found. Its description shows where the input was cut.
    package struct Mismatch<Output: Equatable & Sendable, Failure: Error & Equatable>: Equatable, Sendable, CustomStringConvertible {
        package var cut: Cut
        package var expected: Result<Output, Failure>
        package var actual: Result<Output, Failure>
        /// The input around the cut, with `|` at the cut and unprintable bytes escaped.
        package var context: String

        package var description: String {
            let place = switch cut {
            case .whole: "whole input, against the reference"
            case .at(let offset): "cut at offset \(offset)"
            case .everyByte: "one byte at a time"
            }
            return "\(place): \(context)\n  expected \(expected)\n  actual   \(actual)"
        }
    }

    /// Runs `parse` on `input` whole, cut in two at every offset, and one byte at a time.
    ///
    /// `parse` gets the pieces in order and must start with a new parser each time. Results and
    /// errors are both compared: with `reference`, if given, and otherwise with the whole input's.
    /// Returns `nil` when every run agrees.
    ///
    /// ```swift
    /// let mismatch = SplitCheck.mismatch(in: input, parse: parseReply)
    /// #expect(mismatch == nil)
    /// ```
    ///
    /// Keep the call outside `#expect`: Swift 6.4.4 crashes on a function with typed throws
    /// passed inside the macro.
    package static func mismatch<Output: Equatable & Sendable, Failure: Error & Equatable>(
        in input: [UInt8],
        reference: (([UInt8]) throws(Failure) -> Output)? = nil,
        parse: ([ArraySlice<UInt8>]) throws(Failure) -> Output
    ) -> Mismatch<Output, Failure>? {
        func run(_ pieces: [ArraySlice<UInt8>]) -> Result<Output, Failure> {
            do throws(Failure) { return .success(try parse(pieces)) } catch { return .failure(error) }
        }
        let whole = run([input[...]])
        var expected = whole
        if let reference {
            do throws(Failure) { expected = .success(try reference(input)) } catch { expected = .failure(error) }
        }
        func compare(_ cut: Cut, _ actual: Result<Output, Failure>) -> Mismatch<Output, Failure>? {
            guard actual != expected else { return nil }
            return Mismatch(cut: cut, expected: expected, actual: actual, context: context(of: cut, in: input))
        }

        if let found = compare(.whole, whole) { return found }
        for offset in input.indices.dropFirst() {
            if let found = compare(.at(offset), run([input[..<offset], input[offset...]])) { return found }
        }
        return compare(.everyByte, run(input.indices.map { input[$0...$0] }))
    }

    private static func context(of cut: Cut, in input: [UInt8]) -> String {
        guard case .at(let offset) = cut else { return escaped(input.prefix(64)) + (input.count > 64 ? "…" : "") }
        let start = max(0, offset - 16)
        let end = min(input.count, offset + 16)
        return (start > 0 ? "…" : "") + escaped(input[start..<offset]) + "|" + escaped(input[offset..<end])
            + (end < input.count ? "…" : "")
    }

    private static func escaped(_ bytes: ArraySlice<UInt8>) -> String {
        bytes.map { byte in
            switch byte {
            case 0x0D: "\\r"
            case 0x0A: "\\n"
            case 0x5C: "\\\\"
            case 0x20...0x7E: String(UnicodeScalar(byte))
            default: "\\x" + (byte < 16 ? "0" : "") + String(byte, radix: 16, uppercase: true)
            }
        }.joined()
    }
}
