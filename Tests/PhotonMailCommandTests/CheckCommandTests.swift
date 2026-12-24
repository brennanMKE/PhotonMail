import Foundation
import HTTPTestSupport
import Testing

@Suite(.timeLimit(.minutes(1))) struct CheckCommandTests {
    @Test func exitStatus() async throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appending(path: "docs/example-config.json"), encoding: .utf8)
        let folder = FileManager.default.temporaryDirectory.appending(path: "check-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "c.json"), data = folder.appending(path: "data")
        #expect(text.contains(#""/var/lib/photonmail""#))
        let example = Data(text.replacingOccurrences(of: "/var/lib/photonmail", with: data.path()).utf8)
        func check(_ content: Data) async throws -> (status: Int32, stdout: String, stderr: String) {
            try content.write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path())
            let result = try await ChildProcess.run(program, ["check", file.path()])
            return (result.status, result.stdout, result.stderr)
        }

        // The folder for PhotonMail's own files. It is never made or changed.
        let without = try await check(example)
        #expect(without.status == 1 && without.stdout.contains("  error: there is no such folder; make it"), "\(without.stdout)")
        #expect(!FileManager.default.fileExists(atPath: data.path()))
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o750])
        let open = try await check(example)
        #expect(open.status == 1 && open.stdout.contains("  error: other users have access to the folder"))
        #expect(open.stdout.hasSuffix("1 error, 2 warnings. PhotonMail can't use this file.\n"))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: data.path())
        // Whatever is in there stays as it is.
        try Data("not a ledger".utf8).write(to: data.appending(path: "ledger"))

        // It has warnings, which don't count.
        let good = try await check(example)
        #expect(good.status == 0 && good.stdout.hasSuffix("0 errors, 2 warnings.\n") && good.stderr.isEmpty)
        let broken = try await check(example.dropLast(10))
        #expect(try FileManager.default.contentsOfDirectory(atPath: data.path()) == ["ledger"])
        #expect(try Data(contentsOf: data.appending(path: "ledger")) == Data("not a ledger".utf8))
        #expect(broken.status == 1 && broken.stdout.contains("the file ends too early"))

        let missing = try await ChildProcess.run(program, ["check", folder.path() + "/a\u{202E}b"])
        #expect(missing.status == 1 && missing.stdout.isEmpty)
        #expect(missing.stderr.hasPrefix("photonmail: ") && missing.stderr.contains(#"a\u202eb": can't open it"#))
    }
}
