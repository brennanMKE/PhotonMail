import HTTP1
import HTTPCore
import HTTPServer
import HTTPTestSupport
import PhotonMail
import Testing

/// A PhotonHTTP server built from this package starts and stops.
@Test(.timeLimit(.minutes(1)))
func serverStartsAndStops() async throws {
    let server = Server(listeners: [InMemoryListener()], protocols: [HTTP1()], handler: NotFoundHandler())
    try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask { try await server.run() }
        _ = try await server.waitUntilRunning()
        server.requestShutdown()
        try await group.waitForAll()
    }
}

@Test func versionIsSet() {
    #expect(!PhotonMailVersion.current.isEmpty)
}
