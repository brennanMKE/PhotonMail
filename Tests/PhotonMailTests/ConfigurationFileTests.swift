import Foundation
import HTTPTestSupport
import Testing
@testable import PhotonMail

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// A private folder in `$TMPDIR` with one file.
private final class TestFolder: Sendable {
    let path = FileManager.default.temporaryDirectory.path + "/config-\(UUID().uuidString)"
    var file: String { path + "/c.json" }

    init() throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
        try setMode(0o700, of: path)
        try Data("{}".utf8).write(to: URL(filePath: file))
        try setMode(0o600, of: file)
    }
    deinit { try? FileManager.default.removeItem(atPath: path) }

    func setMode(_ mode: Int, of path: String) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
    }
}

private func problem(_ path: String) -> ConfigurationFile.Problem? {
    do throws(ConfigurationFile.Problem) {
        _ = try ConfigurationFile.load(path)
        return nil
    } catch {
        return error
    }
}

@Suite(.timeLimit(.minutes(1))) struct ConfigurationFileTests {
    @Test func modes() throws {
        let folder = try TestFolder()
        for (mode, expected) in [(0o600, nil), (0o644, nil), (0o400, nil), (0o620, .writableByOthers), (0o602, .writableByOthers)]
            as [(Int, ConfigurationFile.Problem?)] {
            try folder.setMode(mode, of: folder.file)
            #expect(problem(folder.file) == expected)
        }
        try folder.setMode(0o600, of: folder.file)
        for (mode, expected) in [
            (0o755, nil), (0o770, .folderWritableByOthers), (0o702, .folderWritableByOthers), (0o1777, .folderWritableByOthers),
        ] as [(Int, ConfigurationFile.Problem?)] {
            try folder.setMode(mode, of: folder.path)
            #expect(problem(folder.file) == expected)
        }
    }

    @Test func onlyAnOrdinaryFile() throws {
        let folder = try TestFolder()
        try FileManager.default.createSymbolicLink(atPath: folder.path + "/link", withDestinationPath: folder.file)
        #expect(problem(folder.path + "/link") == .isLink)
        #expect(mkfifo(folder.path + "/pipe", 0o600) == 0)
        #expect(problem(folder.path + "/pipe") == .notAFile)
        #expect(problem(folder.path) != nil)
        #expect(problem(folder.path + "/") == .notAFile)
        #expect(problem(folder.path + "/.") == .notAFile)
        #expect(problem(folder.file + "\0.txt") == .notAFile)
        #expect(problem("") == .notAFile)
        #expect(problem(folder.path + "/missing") == .cannotOpen(code: ENOENT))
        #expect(problem(folder.path + "/missing/c.json") == .cannotOpenFolder(code: ENOENT))
        // Belongs to root.
        if geteuid() != 0 { #expect(problem("/etc/hosts") == .otherOwner) }
    }

    @Test func sizeLimit() async throws {
        let folder = try TestFolder()
        let space = Data(repeating: 0x20, count: ConfigurationFile.sizeLimit)
        try space.write(to: URL(filePath: folder.file))
        let bytes = try ConfigurationFile.load(folder.file)
        #expect(bytes.count == ConfigurationFile.sizeLimit)
        let check = try await ConfigurationFile.check(path: folder.file)
        #expect(check.problems.map(\.message) == ["the file ends too early"])
        try (space + [0x20]).write(to: URL(filePath: folder.file))
        #expect(problem(folder.file) == .tooLarge(limit: ConfigurationFile.sizeLimit))
    }

    #if canImport(Darwin)
    /// The mode doesn't show these.
    @Test func accessControlLists() async throws {
        func change(_ arguments: [String]) async throws {
            let result = try await ChildProcess.run(URL(filePath: "/bin/chmod"), arguments)
            #expect(result.status == 0, "\(result.stderr)")
        }
        let folder = try TestFolder()
        try await change(["+a", "everyone deny delete", folder.path])
        #expect(problem(folder.file) == nil)
        try await change(["+a", "everyone allow add_file", folder.path])
        #expect(problem(folder.file) == .folderWritableByOthers)
        try await change(["-N", folder.path])
        try await change(["+a", "everyone allow write", folder.file])
        #expect(problem(folder.file) == .writableByOthers)
    }
    #endif
}
