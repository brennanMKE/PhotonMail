import MailCore
import Testing
@testable import PhotonMail

@Suite(.timeLimit(.minutes(1))) struct OperationIDTests {
    static func hex(_ words: SIMD8<UInt32>) -> String { OperationID(words: words).description }

    @Test(arguments: [
        ("", "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
        ("abc", "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"),
        ("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq",
         "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"),
    ])
    func sha256MatchesFIPS180(message: String, digest: String) {
        #expect(Self.hex(SHA256.digest(Array(message.utf8))) == digest)
    }

    struct Vector: Sendable {
        let key, message: [UInt8]
        let code: String
        init(_ key: [UInt8], _ message: [UInt8], _ code: String) { (self.key, self.message, self.code) = (key, message, code) }
    }

    /// RFC 4231, test cases 1 to 4, 6 and 7. Case 5 is for truncated output, which isn't used.
    static let rfc4231: [Vector] = [
        Vector([UInt8](repeating: 0x0b, count: 20), Array("Hi There".utf8),
         "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7"),
        Vector(Array("Jefe".utf8), Array("what do ya want for nothing?".utf8),
         "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"),
        Vector([UInt8](repeating: 0xaa, count: 20), [UInt8](repeating: 0xdd, count: 50),
         "773ea91e36800e46854db8ebd09181a72959098b3ef8c122d9635514ced565fe"),
        Vector(Array(1...25), [UInt8](repeating: 0xcd, count: 50),
         "82558a389a443c0ea4cc819899f2083a85f0faa3e578f8077a2e3ff46729665b"),
        Vector([UInt8](repeating: 0xaa, count: 131), Array("Test Using Larger Than Block-Size Key - Hash Key First".utf8),
         "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54"),
        Vector([UInt8](repeating: 0xaa, count: 131),
         Array("This is a test using a larger than block-size key and a larger than block-size data. The key needs to be hashed before being used by the HMAC algorithm.".utf8),
         "9b09ffa71b942fcb27635fbcd5b0e944bfdc63644f0713938a7f51535c3a35e2"),
    ]

    @Test(arguments: rfc4231)
    func hmacMatchesRFC4231(_ vector: Vector) {
        #expect(Self.hex(HMACSHA256(key: vector.key).code(for: vector.message)) == vector.code)
    }

    @Test func dependsOnTheSecretAndEveryField() throws {
        let secret = try #require(OperationSecret([UInt8](repeating: 1, count: 32)))
        let other = try #require(OperationSecret([UInt8](repeating: 2, count: 32)))
        func id(_ secret: OperationSecret, _ agent: String, _ key: String, _ account: String) -> OperationID {
            secret.operationID(agent: AgentID(agent), key: key, account: AccountID(account))
        }
        let ids = [
            id(secret, "ab", "c", "work"), id(other, "ab", "c", "work"), id(secret, "a", "bc", "work"),
            id(secret, "ab", "d", "work"), id(secret, "ab", "c", "home"), .random(), .random(),
        ]
        #expect(Set(ids).count == ids.count)
        #expect(id(secret, "ab", "c", "work") == ids[0])
        #expect(OperationSecret([UInt8](repeating: 1, count: 31)) == nil)
    }

    @Test func readsBackItsText() {
        let id = OperationID.random()
        let text = id.description
        #expect(text.utf8.count == 64)
        #expect(OperationID(text) == id)
        for bad in ["", String(text.dropLast()), text + "0", "g" + text.dropFirst(), "A" + text.dropFirst()] {
            #expect(OperationID(bad) == nil)
        }
    }
}
