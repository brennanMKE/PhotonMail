import HTTPServer
import NetworkTransport

/// Where the server gets TLS from. A static build for Linux is made without OpenSSL, so it has none.
enum TLSSupport {
    #if canImport(Network) || OpenSSL
    static let isAvailable = true
    #else
    static let isAvailable = false
    #endif

    /// Said about a configuration with a certificate. It is refused then, never served without TLS.
    static let missing = "this build of PhotonMail has no TLS, so it can't use the certificate in the configuration; "
        + "see docs/LINUX.md"

    static func listener(host: String, port: UInt16, tcp: TCPConfiguration, store: TLSIdentityStore) -> ServerListener {
        #if canImport(Network)
        .byteStream(name: "https") { bind in
            try TCPListener(
                configuration: .init(host: host, port: port, tcp: tcp),
                tls: TLSConfiguration(identityStore: store, alpn: bind.alpnTokens))
        }
        #elseif OpenSSL
        .byteStream(name: "https") { bind in
            try TLSSocketListener(
                configuration: .init(host: host, port: port, tcp: tcp),
                tls: TLSConfiguration(identityStore: store, alpn: bind.alpnTokens))
        }
        #else
        // Not reached, because `ConfiguredServer` refuses the configuration first.
        .byteStream(name: "https") { _ -> BSDSocketListener in throw ConfiguredServer.Refusal.noTLS }
        #endif
    }
}
