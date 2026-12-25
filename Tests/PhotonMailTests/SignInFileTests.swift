import Foundation
import Testing
@testable import PhotonMail

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// A `dataFolder` that is gone after the test.
final class PrivateFolder: Sendable {
    let path: String

    init() throws {
        let folder = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(folder) }
        path = String(cString: folder) + "/people-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }
    deinit { try? FileManager.default.removeItem(atPath: path) }

    func text(_ name: String) throws -> String { try String(contentsOfFile: path + "/" + name, encoding: .utf8) }
    func mode(_ name: String) throws -> Int? { try FileManager.default.attributesOfItem(atPath: path + "/" + name)[.posixPermissions] as? Int }
    func write(_ text: String, to name: String, mode: Int = 0o600) throws {
        try Data(text.utf8).write(to: URL(filePath: path + "/" + name))
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path + "/" + name)
    }
}

private let homeProvider = MailConfiguration.SignInSettings.Provider(name: "home", issuer: "https://id.example.com", clientID: "photonmail")

@Suite(.timeLimit(.minutes(1))) struct SignInFileTests {
    @Test func theKeyIsMadeOnceAndIsPrivate() async throws {
        let folder = try PrivateFolder()
        let file = SignInFile(dataFolder: folder.path)
        #expect(try await file.states(of: [homeProvider]) == [.missing])
        let first = try await file.prepare()
        #expect(first.cookieKey.count == 32 && Set(first.cookieKey).count > 8)
        #expect(try await file.prepare().cookieKey == first.cookieKey)
        #expect(try folder.mode("sign-in") == 0o600)
        // Another folder has another one.
        let other = try PrivateFolder()
        #expect(try await SignInFile(dataFolder: other.path).prepare().cookieKey != first.cookieKey)
        // Printing shows nothing.
        var dumped = ""
        dump(first, to: &dumped)
        #expect("\(first)" == "SignInFile.Secrets(hidden)" && !dumped.contains("\(first.cookieKey[0]), "))
    }

    /// Whoever can change the configuration can't have the secret sent somewhere else.
    @Test func aClientSecretIsOnlyForItsIssuerAndClient() async throws {
        let folder = try PrivateFolder()
        let file = SignInFile(dataFolder: folder.path)
        let key = try await file.prepare().cookieKey
        try file.store("invented-secret", for: homeProvider, owner: geteuid())
        let secrets = try await file.prepare()
        #expect(secrets.secret(for: homeProvider) == "invented-secret" && secrets.cookieKey == key)
        for other in [
            MailConfiguration.SignInSettings.Provider(name: "home", issuer: "https://id.example.org", clientID: "photonmail"),
            .init(name: "home", issuer: "https://id.example.com", clientID: "other"),
        ] {
            #expect(secrets.secret(for: other) == nil && secrets.state(of: other) == .storedForOther)
        }
        try file.store("second-secret", for: homeProvider, owner: geteuid())
        #expect(try !folder.text("sign-in").contains("invented-secret"))
        #expect(try await file.prepare().secret(for: homeProvider) == "second-secret")

        for wrong in ["", "with space", "é", "line\n", String(repeating: "x", count: 1025)] {
            #expect(throws: PrivateFile.Problem.unusable) { try file.store(wrong, for: homeProvider, owner: geteuid()) }
        }
    }

    @Test func aNewKeyKeepsTheClientSecrets() async throws {
        let folder = try PrivateFolder()
        let file = SignInFile(dataFolder: folder.path)
        // Without a file there is nothing to replace.
        try await file.replaceKey()
        try file.store("invented-secret", for: homeProvider, owner: geteuid())
        let old = try await file.prepare()
        try await file.replaceKey()
        let new = try await file.prepare()
        #expect(new.cookieKey != old.cookieKey && new.secret(for: homeProvider) == "invented-secret")
    }

    @Test(arguments: [
        "", "{}", #"{"version":1,"cookieKey":"","clients":[]}"#, #"{"version":2,"cookieKey":"\#(String(repeating: "a", count: 64))","clients":[]}"#,
        #"{"version":1,"cookieKey":"\#(String(repeating: "a", count: 62))","clients":[]}"#,
        #"{"version":1,"cookieKey":"\#(String(repeating: "a", count: 64))","clients":[{"provider":"home"}]}"#,
        #"{"version":1,"cookieKey":"\#(String(repeating: "a", count: 64))","clients":[],"clients":[]}"#,
    ])
    func aDamagedFileIsNotReplaced(text: String) async throws {
        let folder = try PrivateFolder()
        try folder.write(text, to: "sign-in")
        await #expect(throws: SignInFile.Problem(reason: .damaged)) { _ = try await SignInFile(dataFolder: folder.path).prepare() }
        #expect(try folder.text("sign-in") == text)
    }

    @Test func aFileThatOthersCanReadIsNotUsed() async throws {
        let folder = try PrivateFolder()
        let file = SignInFile(dataFolder: folder.path)
        _ = try await file.prepare()
        try folder.write(try folder.text("sign-in"), to: "sign-in", mode: 0o644)
        await #expect(throws: SignInFile.Problem(reason: .openToOthers)) { _ = try await file.prepare() }
    }
}
