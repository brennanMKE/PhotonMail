import Foundation
import HTTPTestSupport
import Testing

private var program: URL {
    get throws {
        var folder = Bundle(for: Marker.self).bundleURL
        while folder.path() != "/" {
            folder.deleteLastPathComponent()
            let program = folder.appending(path: "photonmail")
            if FileManager.default.isExecutableFile(atPath: program.path()) { return program }
        }
        throw CocoaError(.fileNoSuchFile)
    }
}
private final class Marker {}

@Suite(.timeLimit(.minutes(1))) struct CheckCommandTests {
    @Test func exitStatus() async throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let example = try Data(contentsOf: root.appending(path: "docs/example-config.json"))
        let folder = FileManager.default.temporaryDirectory.appending(path: "check-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "c.json")
        func check(_ content: Data) async throws -> (status: Int32, stdout: String, stderr: String) {
            try content.write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path())
            let result = try await ChildProcess.run(program, ["check", file.path()])
            return (result.status, result.stdout, result.stderr)
        }

        // It has warnings, which don't count.
        let good = try await check(example)
        #expect(good.status == 0 && good.stdout.hasSuffix("0 errors, 3 warnings.\n") && good.stderr.isEmpty)
        let broken = try await check(example.dropLast(10))
        #expect(broken.status == 1 && broken.stdout.contains("the file ends too early"))

        let missing = try await ChildProcess.run(program, ["check", folder.path() + "/a\u{202E}b"])
        #expect(missing.status == 1 && missing.stdout.isEmpty)
        #expect(missing.stderr.hasPrefix("photonmail: ") && missing.stderr.contains(#"a\u202eb": can't open it"#))
    }
}
