import ACME
import Foundation
import HTTP1
import HTTPCore
import HTTPServer
import NetworkTransport
import OpenIDConnect
import Synchronization
import Testing
@testable import PhotonMail

/// Percent-encoded fields, as browsers and providers send them.
enum Form {
    static func decode(_ text: String) -> [String: String] {
        var fields: [String: String] = [:]
        for pair in text.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map {
                $0.replacing("+", with: " ").removingPercentEncoding ?? ""
            }
            fields[parts[0]] = parts.count > 1 ? parts[1] : ""
        }
        return fields
    }

    static func encode(_ fields: [(String, String)]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return fields.map { "\($0.0)=\($0.1.addingPercentEncoding(withAllowedCharacters: allowed)!)" }.joined(separator: "&")
    }
}

/// An identity provider with invented people. Its key is made for each test and exists only in memory.
final class FakeProvider: ProviderTransport {
    struct State {
        /// Replaces or removes (`nil`) claims of the next tokens, as JSON.
        var claims: [String: String?] = [:]
        var codes: [String: (query: [String: String], subject: String)] = [:]
        var isDown = false
        /// Forgets that a code was used, as a bad provider might.
        var codesStay = false
        /// What came to the address for tokens.
        var forms: [[String: String]] = []
        var authorizations: [String] = []
    }

    let issuer = "https://id.example.com"
    let now: @Sendable () -> Int64
    private let key: any ACMESigningKey
    private let state = Mutex(State())

    init(now: @escaping @Sendable () -> Int64) throws {
        self.now = now
        key = try ACMECrypto.platform.generateKey(.p256)
    }

    func change(_ body: (inout sending State) -> Void) { state.withLock { body(&$0) } }
    var forms: [[String: String]] { state.withLock { $0.forms } }
    var authorizations: [String] { state.withLock { $0.authorizations } }

    /// Its page for signing in: `subject` signs in, and the browser is sent back to the returned address.
    func signIn(_ subject: String, at location: String) throws -> String {
        try #require(location.hasPrefix(issuer + "/authorize?"), "\(location)")
        let query = Form.decode(String(location.split(separator: "?", maxSplits: 1)[1]))
        let code = "code-\(UUID().uuidString)"
        state.withLock { $0.codes[code] = (query, subject) }
        return try #require(query["redirect_uri"]) + "?" + Form.encode([("code", code), ("state", query["state"] ?? ""), ("iss", issuer)])
    }

    private static func base64(_ bytes: some Sequence<UInt8>) -> String {
        Data(bytes).base64EncodedString().replacing("+", with: "-").replacing("/", with: "_").replacing("=", with: "")
    }

    private func token(_ claims: [String: String?]) throws -> String {
        let text = claims.compactMap { name, value in value.map { "\"\(name)\":\($0)" } }.joined(separator: ",")
        let input = Self.base64(#"{"alg":"ES256","kid":"k1"}"#.utf8) + "." + Self.base64("{\(text)}".utf8)
        return input + "." + Self.base64(try key.jwsSignature(for: Array(input.utf8)))
    }

    func send(_ request: ProviderRequest) async throws -> ProviderResponse {
        try state.withLock { state in
            struct Down: Error {}
            if state.isDown { throw Down() }
            func json(_ text: String) -> ProviderResponse { ProviderResponse(status: 200, body: Array(text.utf8)) }
            switch request.url {
            case issuer + "/.well-known/openid-configuration":
                return json("""
                    {"issuer": "\(issuer)", "authorization_endpoint": "\(issuer)/authorize", "token_endpoint": "\(issuer)/token",
                     "jwks_uri": "\(issuer)/keys", "authorization_response_iss_parameter_supported": true}
                    """)
            case issuer + "/keys":
                guard case .ec(let curve, let x, let y) = key.jwk else { throw Down() }
                return json(#"{"keys": [{"kty": "EC", "crv": "\#(curve)", "x": "\#(x)", "y": "\#(y)", "kid": "k1"}]}"#)
            case issuer + "/token":
                let form = Form.decode(request.form ?? "")
                state.forms.append(form)
                if let authorization = request.authorization { state.authorizations.append(authorization) }
                // A code works once, and only for whoever started it.
                let known = state.codes[form["code"] ?? ""]
                if !state.codesStay { state.codes[form["code"] ?? ""] = nil }
                guard let (query, subject) = known, form["redirect_uri"] == query["redirect_uri"],
                      Self.base64(SHA256Digest.of(form["code_verifier"] ?? "")) == query["code_challenge"]
                else { return ProviderResponse(status: 400, body: Array(#"{"error":"invalid_grant"}"#.utf8)) }
                var claims: [String: String?] = [
                    "iss": "\"\(issuer)\"", "sub": "\"\(subject)\"", "aud": "\"\(query["client_id"] ?? "")\"", "nonce": "\"\(query["nonce"] ?? "")\"",
                    "iat": "\(now())", "exp": "\(now() + 300)", "auth_time": "\(now())", "email": "\"\(subject)@example.com\"",
                ]
                claims.merge(state.claims) { $1 }
                return json(#"{"id_token": "\#(try token(claims))", "token_type": "Bearer"}"#)
            default:
                return ProviderResponse(status: 404, body: [])
            }
        }
    }

    // MARK: Over a real connection

    private struct Site: HTTPHandler {
        let provider: FakeProvider
        func handle(_ request: HTTPRequest, context: RequestContext) async throws -> HTTPResponse {
            let body = try await request.body.collect(upTo: 10_000)
            let text = body.readableView.string(in: body)
            let answer = try await provider.send(ProviderRequest(
                url: provider.issuer + request.string(of: request.path), form: text.isEmpty ? nil : text,
                authorization: request.headers.firstValueString(for: .authorization)))
            return HTTPResponse(status: HTTPStatus(code: answer.status), body: .bytes(ByteBuffer(bytes: answer.body)))
        }
    }

    /// Asks a server on this machine what belongs to the issuer.
    struct Loopback: ProviderTransport {
        let issuer: String
        let port: UInt16
        func send(_ request: ProviderRequest) async throws -> ProviderResponse {
            var request = request
            precondition(request.url.hasPrefix(issuer + "/"))
            request.url = "http://127.0.0.1:\(port)" + request.url.dropFirst(issuer.count)
            return try await URLSessionProviderTransport().send(request)
        }
    }

    /// Answers on 127.0.0.1, at a free port, during `body`.
    func serve(_ body: (Loopback) async throws -> Void) async throws {
        let server = Server(
            listeners: [.byteStream(try BSDSocketListener(configuration: .init(host: "127.0.0.1", port: 0)))], protocols: [HTTP1()], handler: Site(provider: self))
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await server.run() }
            defer { group.cancelAll() }
            try await body(Loopback(issuer: issuer, port: try await server.waitUntilRunning()[0].port))
            server.requestShutdown()
            try await group.waitForAll()
        }
    }
}

import MailCore

enum SHA256Digest {
    static func of(_ text: String) -> [UInt8] {
        let words = SHA256.digest(Array(text.utf8))
        return words.indices.flatMap { index in [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: words[index] >> UInt32($0)) } }
    }
}
