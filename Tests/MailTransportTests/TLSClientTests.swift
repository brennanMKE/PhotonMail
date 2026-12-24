// PhotonHTTP has a TLS client only where Network.framework is (docs/LINUX.md).
#if canImport(Network)
import Foundation
import HTTPCore
import HTTPTestSupport
import NetworkTransport
import Testing

/// What PhotonHTTP's TLS client checks and offers, which mail depends on (docs/TLS-CLIENT.md).
///
/// Certificates come from scripts/make-test-ca.sh, which runs when they are missing, and are
/// imported in memory only. Nothing trusts their CA.
@Suite(.timeLimit(.minutes(1))) struct TLSClientTests {
    static let mail = "mail.example.com"
    static let other = "other.example.com"

    static let folder = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appending(path: ".test-identity/mail")

    /// Makes the certificates once per test run.
    static let certificates = Task {
        let script = folder.deletingLastPathComponent().deletingLastPathComponent().appending(path: "scripts/make-test-ca.sh")
        let output = try await ChildProcess.run(URL(filePath: "/bin/sh"), [script.path()], mergeStandardError: true)
        try #require(output.status == 0, "make-test-ca.sh failed: \(output.stdout)")
    }

    static func file(_ name: String) async throws -> [UInt8] {
        try await certificates.value
        return [UInt8](try Data(contentsOf: folder.appending(path: name)))
    }

    /// Runs `body` with the port of a TLS listener that presents the certificate for `host`.
    static func withServer(presenting host: String, _ body: (UInt16) async throws -> Void) async throws {
        let bytes = try await file("\(host).p12")
        let identity: TLSIdentity
        do { identity = try TLSIdentity(pkcs12: bytes, password: "photonmail-test") } catch {
            Issue.record("can't import .test-identity/mail/\(host).p12: \(error)")
            throw error
        }
        let listener = try TCPListener(tls: TLSConfiguration(identity: identity))
        let port = try await listener.start()
        do { try await body(port) } catch {
            await listener.close()
            throw error
        }
        await listener.close()
    }

    /// The same servers accept a pinned client below, so these refusals are about trust. They can't
    /// show that the name is checked: an untrusted CA is refused first. See docs/TLS-CLIENT.md.
    @Test(arguments: [mail, other]) func refusesACertificateTheSystemDoesNotTrust(presented: String) async throws {
        try await Self.withServer(presenting: presented) { port in
            let error = await #expect(throws: TransportError.self) {
                let tls = TLSClientConfiguration(alpn: [], serverName: Self.mail)
                let transport = try await TCPTransport.connect(host: "127.0.0.1", port: port, tls: tls)
                await transport.close(.abort)
            }
            guard case .failed(let code)? = error else {
                Issue.record("not a TLS failure: \(String(describing: error))")
                return
            }
            // Secure Transport's error codes.
            #expect((-9899 ... -9800).contains(code), "code \(code)")
        }
    }

    /// Why production code must never set a pin.
    @Test(arguments: [mail, other]) func aPinReplacesTheTrustAndNameChecks(presented: String) async throws {
        let certificate = try await Self.file("\(presented).der")
        try await Self.withServer(presenting: presented) { port in
            let tls = TLSClientConfiguration(alpn: [], pinnedCertificate: certificate, serverName: Self.mail)
            let transport = try await TCPTransport.connect(host: "127.0.0.1", port: port, tls: tls)
            #expect(transport.info.isSecure)
            #expect(transport.info.negotiatedALPN == nil)
            await transport.close(.normal)
        }
    }

    @Test func offersALPNOnlyWhenAskedAndNothingBelowTLS12() async throws {
        let mail = try await Self.clientHello(TLSClientConfiguration(alpn: [], serverName: Self.mail))
        #expect(mail.extensions[ClientHello.alpn] == nil)
        #expect(mail.versions == [0x0304, 0x0303])

        let http = try await Self.clientHello(TLSClientConfiguration(serverName: Self.mail))
        let offered = try #require(http.extensions[ClientHello.alpn])
        #expect(String(decoding: offered, as: UTF8.self).contains("http/1.1"))
    }

    @Test func refusesASettingBelowTLS12() async throws {
        await #expect(throws: TLSConfigurationError.unsupportedMinimumVersion(TLSVersion(rawValue: 0x0302))) {
            let tls = TLSClientConfiguration(alpn: [], minimumVersion: TLSVersion(rawValue: 0x0302))
            _ = try await TCPTransport.connect(host: "127.0.0.1", port: 1, tls: tls)
        }
    }

    /// The first message `tls` makes a client send, read by a listener that doesn't use TLS.
    static func clientHello(_ tls: TLSClientConfiguration) async throws -> ClientHello {
        try await clientHello { _ = try? await TCPTransport.connect(host: "127.0.0.1", port: $0, tls: tls) }
    }

    /// The same for a client that `connect` runs.
    static func clientHello(_ connect: @escaping @Sendable (UInt16) async -> Void) async throws -> ClientHello {
        let listener = try TCPListener()
        let port = try await listener.start()
        return try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { await connect(port) }
            var connections = listener.connections.makeAsyncIterator()
            let server = try #require(try await connections.next())
            var buffer = ByteBuffer()
            var bytes: [UInt8] = []
            // A record: type, version, two length bytes, then the message.
            while bytes.count < 5 || bytes.count < 5 + Int(bytes[3]) << 8 + Int(bytes[4]) {
                guard try await server.receive(into: &buffer, maxLength: 16 * 1024) > 0 else { break }
                bytes = buffer.withUnsafeReadableBytes { [UInt8]($0) }
            }
            await server.close(.abort)
            await listener.close()
            return try #require(ClientHello(record: bytes))
        }
    }
}

/// The extensions of a TLS ClientHello (RFC 8446 section 4.1.2).
struct ClientHello {
    static let serverName = 0
    static let alpn = 16
    static let supportedVersions = 43

    var extensions: [Int: [UInt8]] = [:]

    /// The versions offered, without the reserved values of RFC 8701.
    var versions: [Int] {
        guard let list = extensions[Self.supportedVersions]?.dropFirst() else { return [] }
        return stride(from: list.startIndex, to: list.endIndex - 1, by: 2)
            .map { Int(list[$0]) << 8 + Int(list[$0 + 1]) }
            .filter { $0 & 0x0F0F != 0x0A0A }
    }

    /// Returns `nil` if `record` isn't a whole ClientHello.
    init?(record: [UInt8]) {
        var rest = record[...]
        func take(_ count: Int) -> ArraySlice<UInt8>? {
            guard rest.count >= count else { return nil }
            defer { rest = rest.dropFirst(count) }
            return rest.prefix(count)
        }
        func number(_ size: Int) -> Int? { take(size)?.reduce(0) { $0 << 8 + Int($1) } }

        // Record type 22 and header, message type 1 and length, version and random.
        guard number(1) == 22, take(4) != nil, number(1) == 1, take(3) != nil, take(34) != nil,
              let session = number(1), take(session) != nil,
              let ciphers = number(2), take(ciphers) != nil,
              let compression = number(1), take(compression) != nil,
              number(2) != nil
        else { return nil }
        while !rest.isEmpty {
            guard let type = number(2), let length = number(2), let body = take(length) else { return nil }
            extensions[type] = [UInt8](body)
        }
    }
}
#endif
