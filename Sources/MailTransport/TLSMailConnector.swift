import HTTPCore
package import NetworkTransport

/// Opens connections to one mail server, with TLS from the start.
///
/// The system checks the certificate, also that it is for the server's name. Then the name is checked here again,
/// because nobody could show yet that the system does it in every case (docs/TLS-CLIENT.md). Nothing is sent before
/// both. There is no way to accept another certificate.
package struct TLSMailConnector: Sendable {
    #if canImport(Network)
    package typealias Transport = TCPTransport
    #else
    package typealias Transport = BSDSocketTransport
    #endif
    /// Whether a certificate (DER) is for this name.
    package typealias NameCheck = @Sendable (_ certificate: [UInt8], _ name: String) -> Bool

    let name: String
    let port: UInt16
    /// Where to connect. Only tests give an address of their own, which never changes what is checked.
    let host: String
    private let isNamed: NameCheck

    /// - Parameter name: of the server. It is looked up, and must be in the certificate.
    package init(name: String, port: UInt16, isNamed: @escaping NameCheck) {
        self.init(name: name, port: port, host: name, isNamed: isNamed)
    }

    init(name: String, port: UInt16, host: String, isNamed: @escaping NameCheck) {
        self.name = name
        self.port = port
        self.host = host
        self.isNamed = isNamed
    }

    /// Returns a connection to the right server, or throws a ``ConnectionProblem``. It has no time limit, so its
    /// caller needs one. Cancelling ends it.
    package func connect() async throws -> Transport {
        #if canImport(Network)
        let transport: Transport
        do {
            // Never a pin: it would replace all checks. No ALPN, because the default offers HTTP.
            transport = try await TCPTransport.connect(host: host, port: port, tls: TLSClientConfiguration(alpn: [], serverName: name))
        } catch {
            throw ConnectionProblem(error)
        }
        return try await checked(transport)
        #else
        throw ConnectionProblem.noTLSClient
        #endif
    }

    /// Returns `transport`, or closes it if its server didn't show a certificate for the name.
    func checked(_ transport: Transport) async throws(ConnectionProblem) -> Transport {
        let info = transport.info
        guard info.isSecure else {
            await transport.close(.abort)
            throw .notSecure
        }
        guard let certificate = info.peerCertificateChain?.first, isNamed(certificate, name) else {
            await transport.close(.abort)
            throw .otherName
        }
        return transport
    }
}
