// The tests need PhotonHTTP's TLS client, which is only where Network.framework is (docs/LINUX.md).
#if canImport(Network)
import Foundation
import HTTPCore
import MailTestSupport
import NetworkTransport
import Synchronization
import Testing
@testable import MailTransport

/// The connections to real mail servers, against servers on 127.0.0.1. No name is looked up: `host` is always given.
@Suite(.timeLimit(.minutes(1))) struct TLSMailConnectorTests {
    /// What the check of the name was asked.
    private final class Names: Sendable {
        private let state = Mutex<[String]>([])
        var asked: [String] { state.withLock { $0 } }
        func ask(_ name: String) { state.withLock { $0.append(name) } }
    }

    private static func connector(port: UInt16, _ names: Names = Names(), isNamed: Bool = true) -> TLSMailConnector {
        TLSMailConnector(name: TLSClientTests.mail, port: port, host: "127.0.0.1") { _, name in
            names.ask(name)
            return isNamed
        }
    }

    /// It is the right name, but nothing trusts who says so.
    @Test func aCertificateThatTheSystemDoesNotTrustIsRefused() async throws {
        try await TLSClientTests.withServer(presenting: TLSClientTests.mail) { port in
            let names = Names()
            await #expect(throws: ConnectionProblem.certificateRefused) { _ = try await Self.connector(port: port, names).connect() }
            #expect(names.asked == [])
        }
    }

    @Test func offersTheServerNameAndNoALPN() async throws {
        let hello = try await TLSClientTests.clientHello { port in _ = try? await Self.connector(port: port).connect() }
        let name = try #require(hello.extensions[ClientHello.serverName])
        #expect(String(decoding: name, as: UTF8.self).hasSuffix(TLSClientTests.mail))
        #expect(hello.extensions[ClientHello.alpn] == nil && hello.versions == [0x0304, 0x0303])
    }

    /// The pin stands for a system that accepts the certificate without looking at the name.
    @Test(arguments: [true, false]) func theNameIsCheckedHereToo(isNamed: Bool) async throws {
        let certificate = try await TLSClientTests.file("\(TLSClientTests.other).der")
        try await TLSClientTests.withServer(presenting: TLSClientTests.other) { port in
            let tls = TLSClientConfiguration(alpn: [], pinnedCertificate: certificate, serverName: TLSClientTests.mail)
            let transport = try await TCPTransport.connect(host: "127.0.0.1", port: port, tls: tls)
            let connector = TLSMailConnector(name: TLSClientTests.mail, port: port, host: "127.0.0.1") { found, name in
                #expect(found == certificate && name == TLSClientTests.mail)
                return isNamed
            }
            if isNamed {
                _ = try await connector.checked(transport)
                await transport.close(.normal)
            } else {
                await #expect(throws: ConnectionProblem.otherName) { _ = try await connector.checked(transport) }
                // It is closed.
                await #expect(throws: (any Error).self) { try await transport.send(ByteBuffer(bytes: [1]), endOfStream: false) }
            }
        }
    }

    @Test func withoutTLSNothingIsAccepted() async throws {
        let listener = try TCPListener()
        let port = try await listener.start()
        let transport = try await TCPTransport.connect(host: "127.0.0.1", port: port)
        let names = Names()
        await #expect(throws: ConnectionProblem.notSecure) { _ = try await Self.connector(port: port, names).checked(transport) }
        #expect(names.asked == [])
        await listener.close()
        // Nobody listens there now.
        await #expect(throws: ConnectionProblem.system(code: ECONNREFUSED)) { _ = try await Self.connector(port: port).connect() }
    }

    @Test(arguments: [
        (TransportError.failed(code: -9813), .certificateRefused), (TransportError.failed(code: -9814), .certificateRefused),
        (TransportError.failed(code: -9843), .certificateRefused), (TransportError.failed(code: -9836), .tls(code: -9836)),
        (TransportError.failed(code: -65554), .unknownServer), (TransportError.failed(code: ENETUNREACH), .system(code: ENETUNREACH)),
        (TransportError.timedOut, .timedOut), (TransportError.connectionReset, .connectionLost),
        (PasswordProblem.missing, .password(.missing)), (ConnectionProblem.otherName, .otherName),
        (MailConnectionError.notSecure, .notSecure), (MailConnectionError.timedOut, .timedOut), (CancellationError(), .connectionLost),
    ] as [(any Error, ConnectionProblem)])
    func whatAnErrorMeans(error: any Error, problem: ConnectionProblem) {
        #expect(ConnectionProblem(error) == problem)
    }
}
#endif
