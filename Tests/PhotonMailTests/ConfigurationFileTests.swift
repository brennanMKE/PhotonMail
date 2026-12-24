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

private func folderProblem(_ path: String) async -> DataFolder.Problem? {
    do throws(DataFolder.Problem) {
        try await DataFolder.check(path)
        return nil
    } catch {
        return error
    }
}

@Suite(.timeLimit(.minutes(1))) struct DataFolderTests {
    @Test func onlyThisUserHasAccess() async throws {
        let folder = try TestFolder()
        for (mode, expected) in [
            (0o700, nil), (0o1700, nil), (0o710, .openToOthers), (0o701, .openToOthers), (0o740, .openToOthers), (0o720, .openToOthers),
            (0o755, .openToOthers), (0o777, .openToOthers), (0o500, .notWritable), (0o600, .notWritable),
        ] as [(Int, DataFolder.Problem?)] {
            try folder.setMode(mode, of: folder.path)
            #expect(await folderProblem(folder.path) == expected, "\(String(mode, radix: 8))")
            // It only looks.
            let found = try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int
            #expect(found == mode)
        }
        try folder.setMode(0o700, of: folder.path)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["c.json"])
    }

    @Test func onlyAFolder() async throws {
        let folder = try TestFolder()
        #expect(await folderProblem(folder.file) == .notAFolder)
        #expect(mkfifo(folder.path + "/pipe", 0o600) == 0)
        #expect(await folderProblem(folder.path + "/pipe") == .notAFolder)
        try FileManager.default.createDirectory(atPath: folder.path + "/a", withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        #expect(await folderProblem(folder.path + "/a") == nil)
        try FileManager.default.createSymbolicLink(atPath: folder.path + "/link", withDestinationPath: folder.path + "/a")
        #expect(await folderProblem(folder.path + "/link") == .isLink)
        #expect(await folderProblem(folder.path + "/missing") == .missing)
        #expect(!FileManager.default.fileExists(atPath: folder.path + "/missing"))
        #expect(await folderProblem(folder.file + "/x") == .cannotOpen(code: ENOTDIR))
        // Belongs to root.
        if geteuid() != 0 { #expect(await folderProblem("/usr") == .otherOwner) }
    }

    #if canImport(Darwin)
    /// The mode doesn't show these.
    @Test func accessControlLists() async throws {
        let folder = try TestFolder()
        for (entry, expected) in [("deny:delete", nil), ("allow:read", .openToOthers)] as [(String, DataFolder.Problem?)] {
            try setAccessList(entry, of: folder.path)
            #expect(await folderProblem(folder.path) == expected)
        }
    }
    #endif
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
    }

    /// So that PhotonMail can't change its own configuration, the file and the folder may be root's.
    @Test func theOwner() throws {
        let folder = try TestFolder()
        let user: uid_t = 4242, person: uid_t = 501
        for (folderOwner, fileOwner, expected) in [
            (user, user, nil), (0, 0, nil), (0, user, nil), (user, 0, nil), (0, person, .otherOwner), (user, person, .otherOwner),
            (person, 0, .folderOfOtherOwner), (person, user, .folderOfOtherOwner), (person, person, .folderOfOtherOwner),
        ] as [(uid_t, uid_t, ConfigurationFile.Problem?)] {
            let calls = FakeRoot(user: user)
            try calls.give(folder.path, to: folderOwner)
            try calls.give(folder.file, to: fileOwner)
            for (folderMode, mode) in [(0o750, 0o640), (0o755, 0o644)] {
                try folder.setMode(folderMode, of: folder.path)
                try folder.setMode(mode, of: folder.file)
                var found: ConfigurationFile.Problem?
                do throws(ConfigurationFile.Problem) { _ = try ConfigurationFile.load(folder.file, calls: calls) } catch { found = error }
                #expect(found == expected, "\(folderOwner) \(fileOwner)")
            }
            // Root's file isn't trusted more than another if others can change it, and a key of root's isn't shown to a group.
            try folder.setMode(0o660, of: folder.file)
            #expect(throws: ConfigurationFile.Problem.self) { try ConfigurationFile.load(folder.file, calls: calls) }
            try folder.setMode(0o640, of: folder.file)
            #expect(throws: ConfigurationFile.Problem.self) { try ConfigurationFile.load(folder.file, isSecret: true, calls: calls) }
        }
        // A real file of root's.
        #expect(problem("/etc/hosts") == nil)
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
        let folder = try TestFolder()
        try setAccessList("deny:delete", of: folder.path)
        #expect(problem(folder.file) == nil)
        try setAccessList("allow:write", of: folder.path)
        #expect(problem(folder.file) == .folderWritableByOthers)
        try setAccessList(nil, of: folder.path)
        try setAccessList("allow:write", of: folder.file)
        #expect(problem(folder.file) == .writableByOthers)
    }
    #endif
}

#if canImport(Darwin)
/// Gives the file or folder an access control list with one entry for everybody, or removes the list.
/// `chmod` would need another process, and one that starts holds the locks of this one for a moment.
func setAccessList(_ entry: String?, of path: String) throws {
    let text = "!#acl 1\n" + (entry.map { "group:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:\($0)\n" } ?? "")
    let list = try #require(acl_from_text(text))
    defer { acl_free(UnsafeMutableRawPointer(list)) }
    try #require(acl_set_file(path, ACL_TYPE_EXTENDED, list) == 0, "\(String(cString: strerror(errno)))")
}
#endif
