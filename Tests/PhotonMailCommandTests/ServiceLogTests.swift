import Foundation
import HTTPTestSupport
import PhotonMail
import Testing
@testable import PhotonMailCommand

/// A private folder in `$TMPDIR` for a log.
private final class LogFolder: Sendable {
    let path = FileManager.default.temporaryDirectory.path + "/log-\(UUID().uuidString)"
    var log: String { path + "/p.log" }

    init() throws { try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
    deinit { try? FileManager.default.removeItem(atPath: path) }

    func text(_ name: String = "p.log") -> String { (try? String(contentsOfFile: path + "/" + name, encoding: .utf8)) ?? "" }
    func files() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: path).sorted() }
    func setMode(_ mode: Int, of path: String) throws { try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path) }
    func size(_ name: String) throws -> Int { try #require(FileManager.default.attributesOfItem(atPath: path + "/" + name)[.size] as? Int) }
}

@Suite(.timeLimit(.minutes(1))) struct ServiceLogTests {
    @Test func linesHaveADateAndOnlyItsUserCanReadThem() throws {
        let folder = try LogFolder()
        for text in ["one", "two"] { try ServiceLog(path: folder.log, takesOutput: false).write(text) }
        let lines = folder.text().split(separator: "\n")
        #expect(lines.count == 2 && lines.allSatisfy { $0.wholeMatch(of: /\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ (one|two)/) != nil }, "\(lines)")
        #expect(try FileManager.default.attributesOfItem(atPath: folder.log)[.posixPermissions] as? Int == 0o600)
    }

    @Test func itNeverGrowsOverTheLimit() throws {
        let folder = try LogFolder()
        let log = try ServiceLog(path: folder.log, limit: 1000, takesOutput: false)
        for number in 0..<200 {
            log.write("line \(number) " + String(repeating: "x", count: number * 10))
            #expect(try folder.files().allSatisfy { try folder.size($0) <= 1000 })
        }
        #expect(try folder.files() == ["p.log", "p.log.1"])
        #expect(folder.text().contains("line 199 ") && folder.text("p.log.1").contains("line 198 "))
        // Also if the old file can't be kept.
        try FileManager.default.removeItem(atPath: folder.log + ".1")
        try FileManager.default.createDirectory(atPath: folder.log + ".1", withIntermediateDirectories: false)
        for number in 200..<220 {
            log.write("line \(number) " + String(repeating: "x", count: 300))
            #expect(try folder.size("p.log") <= 1000 && folder.text().contains("line \(number) "))
        }
    }

    @Test func aPlaceThatIsNotPrivateIsRefused() throws {
        let folder = try LogFolder()
        func isRefused(_ path: String) -> Bool { (try? ServiceLog(path: path, takesOutput: false)) == nil }
        #expect(isRefused("p.log") && isRefused(folder.path + "/") && isRefused(folder.path + "/missing/p.log") && isRefused(folder.log + "\0"))
        for mode in [0o750, 0o705, 0o770] {
            try folder.setMode(mode, of: folder.path)
            #expect(isRefused(folder.log))
        }
        try folder.setMode(0o700, of: folder.path)
        #expect(try folder.files() == [])

        let other = folder.path + "/other"
        try Data("precious".utf8).write(to: URL(filePath: other))
        try folder.setMode(0o600, of: other)
        try FileManager.default.createSymbolicLink(atPath: folder.log, withDestinationPath: other)
        #expect(isRefused(folder.log))
        try FileManager.default.removeItem(atPath: folder.log)
        try FileManager.default.linkItem(atPath: other, toPath: folder.log)
        #expect(isRefused(folder.log))
        try FileManager.default.removeItem(atPath: folder.log)
        #expect(mkfifo(folder.log, 0o600) == 0 && isRefused(folder.log))
        try FileManager.default.removeItem(atPath: folder.log)
        try Data().write(to: URL(filePath: folder.log))
        try folder.setMode(0o640, of: folder.log)
        #expect(isRefused(folder.log))
        #expect(folder.text("other") == "precious")
    }

    /// Changes this test program, but only to more.
    @Test func moreFilesMayBeOpen() {
        func limit() -> rlimit {
            var limit = rlimit()
            #if canImport(Glibc)
            getrlimit(__rlimit_resource_t(RLIMIT_NOFILE.rawValue), &limit)
            #else
            getrlimit(RLIMIT_NOFILE, &limit)
            #endif
            return limit
        }
        let before = limit()
        PhotonMailCommand.raiseFileLimit(to: before.rlim_cur + 1)
        #expect(limit().rlim_cur == min(before.rlim_cur + 1, before.rlim_max))
        PhotonMailCommand.raiseFileLimit(to: 1)
        #expect(limit().rlim_cur >= before.rlim_cur)
    }

    /// The real program with the first configuration that scripts/macos/install.sh writes.
    @Test func theInstalledServiceStartsAndWritesOnlyThere() async throws {
        let folder = try LogFolder()
        let script = try String(contentsOf: URL(filePath: #filePath).appending(path: "../../../scripts/macos/service.sh").standardized, encoding: .utf8)
        let start = try #require(script.range(of: "\nCONFIGURATION_TEXT='")), end = try #require(script.range(of: "\n'\n", range: start.upperBound..<script.endIndex))
        let text = script[start.upperBound..<end.lowerBound]
        #expect(text.contains(#""dataFolder": "'$DATA'""#) && text.contains(#""port": 8143"#))
        let configuration = folder.path + "/c.json"
        func write(_ text: String) throws {
            try Data(text.utf8).write(to: URL(filePath: configuration))
            try folder.setMode(0o600, of: configuration)
        }
        try write(String(text).replacing("'$DATA'", with: folder.path).replacing("8143", with: "0"))
        // The script tries this before it starts the service.
        let check = try await ChildProcess.run(program, ["check", configuration])
        #expect(check.status == 0, "\(check.stdout)\(check.stderr)")

        let child = try ChildProcess(executable: program, arguments: ["serve", "--config", configuration, "--log", folder.log])
        defer { child.kill() }
        while !folder.text().contains("Z listening on 127.0.0.1:") { try await Task.sleep(for: .milliseconds(5)) }
        child.signal(SIGTERM)
        // launchd starts it again only after an error.
        #expect(try await child.waitForExit(timeout: .seconds(5)) == 0)
        #expect(child.stdout.isEmpty && child.stderr.isEmpty)

        try write("{")
        let wrong = try await ChildProcess.run(program, ["serve", "--config", configuration, "--log", folder.log])
        #expect(wrong.status == 1 && wrong.stdout.isEmpty && wrong.stderr.isEmpty)
        #expect(folder.text().contains("Z stopped: can't use "))
        // Without a log, the reason is on the terminal.
        let nowhere = try await ChildProcess.run(program, ["serve", "--config", configuration, "--log", folder.path + "/missing/p.log"])
        #expect(nowhere.status == 1 && nowhere.stderr.contains("the folder of the log"))
    }
}
