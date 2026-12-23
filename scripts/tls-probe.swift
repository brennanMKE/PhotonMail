// Shows what Network.framework does where PhotonHTTP can't yet be asked (docs/TLS-CLIENT.md):
// host name checks with a test CA, and adding TLS to an open connection (STARTTLS).
//
//   scripts/make-test-ca.sh && swift scripts/tls-probe.swift .test-identity/mail
//
// Not part of the package. It listens on 127.0.0.1, imports the identities in memory only, and
// changes no trust settings. It uses dispatch queues because Network.framework requires them.

import Dispatch
import Foundation
import Network
import Security

setvbuf(stdout, nil, _IOLBF, 0)
let folder = URL(fileURLWithPath: CommandLine.arguments[1])
let queue = DispatchQueue(label: "probe")
DispatchQueue.global().asyncAfter(deadline: .now() + 60) {
    print("time limit reached")
    exit(1)
}

func file(_ name: String) -> Data { try! Data(contentsOf: folder.appendingPathComponent(name)) }

func identity(_ host: String) -> sec_identity_t {
    var items: CFArray?
    let options: [String: Any] = [
        kSecImportExportPassphrase as String: "photonmail-test",
        kSecImportToMemoryOnly as String: true,
    ]
    let status = SecPKCS12Import(file("\(host).p12") as CFData, options as CFDictionary, &items)
    precondition(status == errSecSuccess, "import failed: \(status)")
    let item = (items as! [[String: Any]])[0]
    return sec_identity_create(item[kSecImportItemIdentity as String] as! SecIdentity)!
}

/// Client TLS options. With `anchored`, the test CA is the only trusted root for this connection.
/// Nothing sets the host name to check: the point is to see whether Network.framework already did.
func clientTLS(serverName: String?, anchored: Bool) -> NWProtocolTLS.Options {
    let tls = NWProtocolTLS.Options()
    let options = tls.securityProtocolOptions
    if let serverName { sec_protocol_options_set_tls_server_name(options, serverName) }
    if anchored {
        sec_protocol_options_set_verify_block(options, { _, secTrust, complete in
            let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
            var policies: CFArray?
            SecTrustCopyPolicies(trust, &policies)
            for policy in policies as! [SecPolicy] {
                let properties = SecPolicyCopyProperties(policy) as? [String: Any] ?? [:]
                print("    host name in the connection's trust policy:", properties[kSecPolicyName as String] ?? "none")
            }
            let anchor = SecCertificateCreateWithData(nil, file("ca.der") as CFData)!
            SecTrustSetAnchorCertificates(trust, [anchor] as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, true)
            SecTrustSetNetworkFetchAllowed(trust, false)
            var error: CFError?
            let accepted = SecTrustEvaluateWithError(trust, &error)
            if let error { print("    evaluation:", CFErrorGetCode(error), CFErrorCopyDescription(error)!) }
            complete(accepted)
        }, queue)
    }
    return tls
}

func serverTLS(_ host: String) -> NWProtocolTLS.Options {
    let tls = NWProtocolTLS.Options()
    sec_protocol_options_set_local_identity(tls.securityProtocolOptions, identity(host))
    return tls
}

/// Talks in cleartext, then adds TLS above itself on the same connection.
final class StartTLS: NWProtocolFramerImplementation {
    static let label = "STARTTLS"
    static let definition = NWProtocolFramer.Definition(implementation: StartTLS.self)
    nonisolated(unsafe) static var client: NWProtocolTLS.Options!
    nonisolated(unsafe) static var server: NWProtocolTLS.Options!
    /// The side whose remote port is this one is the client.
    nonisolated(unsafe) static var listenerPort: NWEndpoint.Port!
    var isClient = false

    init(framer: NWProtocolFramer.Instance) {}

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult {
        if case .hostPort(_, let port) = framer.remote { isClient = port == Self.listenerPort }
        if isClient { framer.writeOutput(data: Data("STARTTLS\r\n".utf8)) }
        return .willMarkReady
    }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        let expected = isClient ? "220 ready\r\n" : "STARTTLS\r\n"
        var line = ""
        _ = framer.parseInput(minimumIncompleteLength: expected.utf8.count, maximumLength: expected.utf8.count) { bytes, _ in
            guard let bytes, bytes.count == expected.utf8.count else { return 0 }
            line = String(decoding: bytes, as: UTF8.self)
            return bytes.count
        }
        guard line == expected else { return expected.utf8.count }
        print("    \(isClient ? "client" : "server") read in cleartext:", line.dropLast())  // CR LF is one Character
        if !isClient { framer.writeOutput(data: Data("220 ready\r\n".utf8)) }
        try! framer.prependApplicationProtocol(options: isClient ? Self.client : Self.server)
        framer.passThroughInput()
        framer.passThroughOutput()
        framer.markReady()
        return 0
    }

    func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message, messageLength: Int, isComplete: Bool) {}
    func wakeup(framer: NWProtocolFramer.Instance) {}
    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) {}
}

func parameters(_ tls: NWProtocolTLS.Options?) -> NWParameters {
    let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
    if tls == nil {
        parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolFramer.Options(definition: StartTLS.definition), at: 0)
    }
    return parameters
}

/// Connects once and prints the outcome. `tls` is nil for STARTTLS.
func run(_ title: String, host: NWEndpoint.Host = "127.0.0.1", server: NWProtocolTLS.Options?, client: NWProtocolTLS.Options?) {
    print(title)
    let local = parameters(server)
    local.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let listener = try! NWListener(using: local)
    let ready = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var accepted: [NWConnection] = []
    listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
    listener.newConnectionHandler = { connection in
        accepted.append(connection)
        connection.start(queue: queue)
        connection.send(content: Data("hello over TLS".utf8), completion: .idempotent)
    }
    listener.start(queue: queue)
    ready.wait()
    StartTLS.listenerPort = listener.port!
    let connection = NWConnection(host: host, port: listener.port!, using: parameters(client))
    connection.stateUpdateHandler = { state in
        switch state {
        case .ready:
            let tls = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata
            print("    CONNECTED, TLS:", tls != nil)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 100) { data, _, _, _ in
                print("    received:", String(decoding: data ?? Data(), as: UTF8.self))
                done.signal()
            }
        case .waiting(let error), .failed(let error):
            print("    REFUSED:", error)
            connection.stateUpdateHandler = nil
            done.signal()
        default: break
        }
    }
    connection.start(queue: queue)
    if done.wait(timeout: .now() + 10) == .timedOut { print("    no result in 10 s") }
    connection.cancel()
    queue.sync { for connection in accepted { connection.cancel() } }
    listener.cancel()
}

let mail = "mail.example.com", other = "other.example.com"
run("1. test CA trusted, right name", server: serverTLS(mail), client: clientTLS(serverName: mail, anchored: true))
run("2. test CA trusted, wrong name", server: serverTLS(other), client: clientTLS(serverName: mail, anchored: true))
run("3. test CA trusted, no server name set, connecting to localhost", host: "localhost",
    server: serverTLS(mail), client: clientTLS(serverName: nil, anchored: true))
run("4. system trust, right name", server: serverTLS(mail), client: clientTLS(serverName: mail, anchored: false))
run("5. system trust, wrong name", server: serverTLS(other), client: clientTLS(serverName: mail, anchored: false))
for (number, name) in [(6, mail), (7, other)] {
    StartTLS.server = serverTLS(name)
    StartTLS.client = clientTLS(serverName: mail, anchored: true)
    run("\(number). STARTTLS, test CA trusted, \(name == mail ? "right" : "wrong") name", server: nil, client: nil)
}
