import Foundation
import HTTPCore
import Testing
@testable import AgentInterface

private func read(
    _ bytes: [UInt8], limits: JSONReader.Limits = .init()
) -> Result<(value: JSONValue, repeatedKeys: [JSONReader.Failure]), JSONReader.Failure> {
    ByteBuffer(bytes: bytes).withReadableSpan { span in
        do throws(JSONReader.Failure) { return .success(try JSONReader.read(span, limits: limits)) } catch { return .failure(error) }
    }
}

private func content(_ text: String) throws -> JSONValue.Content { try read(Array(text.utf8)).get().value.content }

private func failure(_ bytes: [UInt8], limits: JSONReader.Limits = .init()) -> JSONReader.Failure? {
    if case .failure(let failure) = read(bytes, limits: limits) { failure } else { nil }
}

@Suite(.timeLimit(.minutes(1))) struct JSONReaderTests {
    @Test(arguments: [
        ("0", .integer(0)), (" -12\r\n\t", .integer(-12)), ("9223372036854775807", .integer(.max)),
        ("-9223372036854775808", .integer(.min)), ("true", .boolean(true)), ("false", .boolean(false)), ("null", .null),
        ("[]", .array([])), ("{ }", .object([])),
        (#""a\"\\\/\b\f\n\r\t\u0041\u00e9\ud83d\uDE00é😀""#, .string(Array("a\"\\/\u{8}\u{C}\n\r\tA\u{E9}😀é😀".utf8))),
    ] as [(String, JSONValue.Content)])
    func values(text: String, expected: JSONValue.Content) throws {
        #expect(try content(text) == expected)
    }

    @Test func objectsAndPlaces() throws {
        let value = try read(Array(#"{"a": [1, {"b": 2}]}"#.utf8)).get().value
        let inner = JSONValue(
            content: .object([.init(key: [0x62], keyOffset: 11, value: .init(content: .integer(2), offset: 16))]), offset: 10)
        let list = JSONValue(content: .array([.init(content: .integer(1), offset: 7), inner]), offset: 6)
        #expect(value == JSONValue(content: .object([.init(key: [0x61], keyOffset: 1, value: list)]), offset: 0))
    }

    @Test(arguments: [
        ("", .endsTooEarly, 0), ("{", .endsTooEarly, 1), (#"{"a""#, .endsTooEarly, 4), (#""abc"#, .endsTooEarly, 4),
        ("[1,]", .expected(.value), 3), (#"{"a":1,}"#, .expected(.key), 7), ("{a:1}", .expected(.key), 1),
        (#"{"a" 1}"#, .expected(.colon), 5), ("[1 2]", .expected(.commaOrEnd), 3), (#"{"a":1 "b":2}"#, .expected(.commaOrEnd), 7),
        ("{} {}", .expected(.end), 3), ("1 // no", .expected(.end), 2), ("'a'", .expected(.value), 0), ("tru", .expected(.value), 0),
        ("NaN", .expected(.value), 0), ("+1", .expected(.value), 0), (".5", .expected(.value), 0),
        ("1.0", .notAPlainInteger, 0), ("1e3", .notAPlainInteger, 0), ("1E3", .notAPlainInteger, 0), ("01", .notAPlainInteger, 0),
        ("-", .notAPlainInteger, 0), ("-0", .notAPlainInteger, 0), ("-01", .notAPlainInteger, 0),
        ("9223372036854775808", .integerTooLarge, 0), ("-9223372036854775809", .integerTooLarge, 0),
        ("99999999999999999999999999999999999999999999", .integerTooLarge, 0),
        (#""\x""#, .unknownEscape, 1), (#""\u12G4""#, .unknownEscape, 1), ("\"a\nb\"", .controlCharacterInString, 2),
        (#""\ud800""#, .loneSurrogate, 1), (#""\udc00""#, .loneSurrogate, 1), (#""\ud800\u0041""#, .loneSurrogate, 1),
        (#""\ud800x\udc00""#, .loneSurrogate, 1), ("\u{FEFF}{}", .byteOrderMark, 0), ("{\u{A0}}", .expected(.key), 1),
    ] as [(String, JSONReader.Problem, Int)])
    func mistakes(text: String, problem: JSONReader.Problem, offset: Int) throws {
        let found = try #require(failure(Array(text.utf8)))
        #expect(found.problem == problem)
        #expect(found.offset == offset)
    }

    /// Too long, surrogates, too large, cut short, and a stray byte.
    @Test(arguments: [
        [0xC0, 0x80], [0xC1, 0xBF], [0xE0, 0x80, 0x80], [0xED, 0xA0, 0x80], [0xF0, 0x80, 0x80, 0x80], [0xF4, 0x90, 0x80, 0x80],
        [0xF5, 0x80, 0x80, 0x80], [0xE2, 0x82], [0xC3], [0x80], [0xFF], [0xE2, 0x28, 0xA1],
    ] as [[UInt8]])
    func bytesThatAreNotUTF8(bytes: [UInt8]) throws {
        for end in [[0x22], []] as [[UInt8]] {
            let found = try #require(failure([0x22, 0x61] + bytes + end))
            #expect(found.problem == .notUTF8 && found.offset == 2)
        }
    }

    /// The same key in another spelling is still the same key. Two forms of `é` aren't.
    @Test func repeatedKeys() throws {
        let found = try read(Array(#"{"a": {"ab": 1, "\u0061b": 2, "a\u0062": 3}, "é": 1, "e\u0301": 2}"#.utf8)).get()
        #expect(found.repeatedKeys.map(\.offset) == [16, 30])
        #expect(found.repeatedKeys.allSatisfy { $0.problem == .repeatedKey && $0.path == [.key([0x61]), .key([0x61, 0x62])] })
        guard case .object(let members) = found.value.content else { throw CocoaError(.coderInvalidValue) }
        #expect(members.count == 3)
    }

    @Test func pathsOfMistakes() throws {
        let found = try #require(failure(Array(#"{"a": 1, "b": [0, {"c": 1.5}]}"#.utf8)))
        #expect(found.path == [.key([0x62]), .index(1), .key([0x63])])
    }

    @Test func limits() {
        let nested = Array(String(repeating: "[", count: 3).utf8) + Array(String(repeating: "]", count: 3).utf8)
        #expect(failure(nested, limits: .init(depth: 3)) == nil)
        #expect(failure(nested, limits: .init(depth: 2))?.problem == .tooDeep(limit: 2))
        // Beside each other doesn't count.
        #expect(failure(Array("[[],[],{},[]]".utf8), limits: .init(depth: 2)) == nil)
        #expect(failure(Array("[1,2]".utf8), limits: .init(values: 3)) == nil)
        #expect(failure(Array("[1,2]".utf8), limits: .init(values: 2))?.problem == .tooManyValues(limit: 2))
        #expect(failure(Array("[1,2]".utf8), limits: .init(size: 5)) == nil)
        #expect(failure(Array("[1,2]".utf8), limits: .init(size: 4))?.problem == .tooLarge(limit: 4))
        #expect(failure([UInt8](repeating: 0x5B, count: 1 << 20))?.problem == .tooDeep(limit: 16))
    }
}
