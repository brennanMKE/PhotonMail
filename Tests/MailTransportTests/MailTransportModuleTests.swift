import HTTPCore
import HTTPTestSupport
import MailTransport
import NetworkTransport
import Testing

@Test func MailTransportModuleLinks() {
    #expect(MailTransportModule.name == "MailTransport")
}

/// PhotonHTTP's transports are usable from this package.
@Test(.timeLimit(.minutes(1)))
func bytesCrossAnInMemoryPair() async throws {
    let (client, server) = InMemoryTransport.makePair()
    try await server.send(ByteBuffer("* OK ready\r\n"), endOfStream: true)
    var received = ByteBuffer()
    while try await client.receive(into: &received, maxLength: 1024) > 0 {}
    #expect(received.withReadableSpan { span in span.indices.map { span[$0] } } == Array("* OK ready\r\n".utf8))
}
