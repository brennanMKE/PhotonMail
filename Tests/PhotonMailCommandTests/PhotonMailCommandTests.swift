import Foundation
import HTTPCore
import HTTPTestSupport
import NetworkTransport
import PhotonMail
import Testing
@testable import PhotonMailCommand

/// The program that this build made, beside the test bundle.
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

@Test(arguments: [
    (["--version"], PhotonMailCommand.Command.version), (["serve", "--port", "0"], .serve(port: 0)),
    (["serve", "--port", "65535"], .serve(port: 65535)), (["serve", "--port", "65536"], nil), (["serve", "--port", "x"], nil),
    (["serve"], nil), ([], nil), (["--nope"], nil), (["--version", "extra"], nil),
] as [([String], PhotonMailCommand.Command?)])
func readsArguments(arguments: [String], command: PhotonMailCommand.Command?) {
    #expect(PhotonMailCommand.Command(arguments) == command)
}

@Suite(.timeLimit(.minutes(1))) struct ProgramTests {
    @Test func printsItsVersionOrUsage() async throws {
        let version = try await ChildProcess.run(program, ["--version"])
        #expect(version.status == 0 && version.stdout == "photonmail \(PhotonMailVersion.current)\n")
        let nothing = try await ChildProcess.run(program, [])
        #expect(nothing.status == 2 && nothing.stderr.contains("usage:"))
    }

    /// The real program on a real loopback port, stopped by each signal.
    @Test(arguments: [SIGINT, SIGTERM]) func servesOnLoopbackUntilASignal(number: Int32) async throws {
        let child = try ChildProcess(executable: program, arguments: ["serve", "--port", "0"])
        defer { child.kill() }
        let port = try await child.waitForLine { line in
            line.hasPrefix("listening on 127.0.0.1:") ? UInt16(line.split(separator: ":").last ?? "") : nil
        }

        let events = try await BSDSocketTransport.connect(host: "127.0.0.1", port: port)
        try await events.send(ByteBuffer("GET /mail/events HTTP/1.1\r\nHost: localhost\r\n\r\n"), endOfStream: false)
        var received = ByteBuffer()
        func text() -> String { received.readableView.string(in: received) }
        while !text().contains("event: opened") { #expect(try await events.receive(into: &received, maxLength: 4096) > 0) }

        child.signal(number)
        // The open stream ends instead of holding up the server.
        while try await events.receive(into: &received, maxLength: 4096) > 0 {}
        #expect(text().hasSuffix("0\r\n\r\n"))
        await events.close(.normal)
        #expect(try await child.waitForExit(timeout: .seconds(5)) == 0)
    }

    @Test func aPortInUseIsReported() async throws {
        let listener = try BSDSocketListener()
        let port = try await listener.start()
        let result = try await ChildProcess.run(program, ["serve", "--port", "\(port)"])
        #expect(result.status == 1 && result.stderr.hasPrefix("photonmail: "))
        await listener.close()
    }
}
