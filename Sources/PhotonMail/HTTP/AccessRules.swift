import HTTPCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Which requests PhotonMail answers at all. The defaults allow only programs on this machine.
///
/// These checks look at the connection, not only at the server's configuration, because another
/// part of the server may listen on the network.
///
/// **Don't put PhotonMail behind a reverse proxy.** Every request would seem to come from this
/// machine. Requests that a proxy has marked are refused, but not every proxy marks them.
public struct AccessRules: Sendable, Hashable {
    /// Also answer connections from other machines.
    public var allowsRemoteConnections = false
    /// Who may connect through a Unix socket, by user ID. By default only the user who runs the
    /// server.
    public var userIDs: Set<UInt32> = [geteuid()]
    /// Names allowed in `Host` besides `localhost` and loopback addresses. Without a port, and in
    /// lower case. Refusing others stops a web page that points its own name at this machine.
    public var hostNames: [String] = []
    /// Web pages that may send requests, such as `https://mail.example.com`, exactly as browsers
    /// send them. Browsers name the page in `Origin`; other programs don't send that.
    public var origins: [String] = []
    /// Also answer requests that came through a proxy.
    public var allowsProxies = false

    public init() {}

    /// Decides from the head of the request. It takes no lock, shares nothing and allocates
    /// nothing.
    func allow(_ request: HTTPRequest, from connection: ConnectionInfo) -> Bool {
        isAllowed(connection) && isHostAllowed(request) && isOriginAllowed(request)
            && (allowsProxies || !Self.cameThroughProxy(request))
    }

    private func isAllowed(_ connection: ConnectionInfo) -> Bool {
        if connection.localAddress?.unixPath != nil || connection.peerCredentials != nil {
            guard let uid = connection.peerCredentials?.uid else { return false }
            return userIDs.contains(uid)
        }
        if allowsRemoteConnections { return true }
        guard let host = connection.remoteAddress?.host else { return false }
        return host == "::1" || Self.isLoopbackIPv4(host.utf8)
            || (host.hasPrefix("::ffff:") && Self.isLoopbackIPv4(host.utf8.dropFirst(7)))
    }

    /// Checks every place that names the host, since different software believes different ones.
    private func isHostAllowed(_ request: HTTPRequest) -> Bool {
        var isNamed = false
        if !request.authority.isEmpty {
            isNamed = true
            guard request.withSpan(of: request.authority, isLocalName) else { return false }
        }
        for value in request.headers.values(for: .host) {
            isNamed = true
            guard request.withSpan(of: value, isLocalName) else { return false }
        }
        return isNamed
    }

    /// Whether `host`, which may have a port, is this machine or one of ``hostNames``.
    private func isLocalName(_ host: Span<UInt8>) -> Bool {
        var end = 0
        if host.count > 0, host[0] == 0x5B {
            while end < host.count, host[end] != 0x5D { end += 1 }
            guard end < host.count else { return false }
            end += 1
        } else {
            while end < host.count, host[end] != 0x3A { end += 1 }
        }
        if end < host.count {
            guard host[end] == 0x3A else { return false }
            for index in end + 1..<host.count where !(0x30...0x39).contains(host[index]) { return false }
        }
        let name = host.extracting(0..<end)
        return Self.equal(name, "localhost") || Self.equal(name, "[::1]") || Self.isLoopbackIPv4(name)
            || hostNames.contains { Self.equal(name, $0) }
    }

    private func isOriginAllowed(_ request: HTTPRequest) -> Bool {
        for value in request.headers.values(for: .origin) {
            let isKnown = request.withSpan(of: value) { origin in
                origins.contains { Self.equal(origin, $0, ignoringCase: false) }
            }
            guard isKnown else { return false }
        }
        return true
    }

    private static func cameThroughProxy(_ request: HTTPRequest) -> Bool {
        request.headers.contains(.forwarded) || request.headers.contains(.xForwardedFor)
            || request.headers.contains(.xForwardedHost) || request.headers.contains(.xForwardedProto)
            || request.headers.contains(.via)
    }

    /// - Parameter ignoringCase: Compares ASCII letters of `bytes` as lower case.
    private static func equal(_ bytes: Span<UInt8>, _ text: String, ignoringCase: Bool = true) -> Bool {
        guard bytes.count == text.utf8.count else { return false }
        var index = 0
        for expected in text.utf8 {
            var byte = bytes[index]
            if ignoringCase, (0x41...0x5A).contains(byte) { byte |= 0x20 }
            guard byte == expected else { return false }
            index += 1
        }
        return true
    }

    /// Whether `host` is four decimal numbers that start with 127. So `127.example.com` isn't.
    private static func isLoopbackIPv4(_ host: some Collection<UInt8>) -> Bool {
        var address = IPv4Reader()
        for byte in host { address.read(byte) }
        return address.isLoopback
    }

    private static func isLoopbackIPv4(_ host: Span<UInt8>) -> Bool {
        var address = IPv4Reader()
        for index in host.indices { address.read(host[index]) }
        return address.isLoopback
    }
}

/// Reads a dotted decimal address. Other forms, such as `127.1`, are not accepted.
private struct IPv4Reader {
    private var first = 0
    private var dots = 0
    private var number = 0
    private var digits = 0
    private var isValid = true

    mutating func read(_ byte: UInt8) {
        switch byte {
        case 0x30...0x39:
            // No leading zeros: some software reads them as octal.
            if digits > 0, number == 0 { isValid = false }
            number = min(number * 10 + Int(byte - 0x30), 256)
            digits += 1
        case 0x2E:
            endNumber()
            if dots == 0 { first = number }
            dots += 1
            (number, digits) = (0, 0)
        default:
            isValid = false
        }
    }

    private mutating func endNumber() { if digits == 0 || number > 255 { isValid = false } }

    var isLoopback: Bool {
        var last = self
        last.endNumber()
        return last.isValid && dots == 3 && first == 127
    }
}
