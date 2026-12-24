package import HTTPCore
import MailCore

/// The versions of the Model Context Protocol that PhotonMail speaks. See docs/API.md.
package enum MCPVersion: String, Sendable, CaseIterable {
    /// Every request says its version and is answered on its own.
    case current = "2026-07-28"
    /// Starts with `initialize`. Kept because many clients don't speak the current one yet.
    case older = "2025-11-25"
}

/// The number of a request, sent back with its answer.
package enum MCPRequestID: Sendable, Equatable {
    /// Longest text, in bytes.
    static let limit = 256

    case text(String)
    case number(Int)

    var json: JSONOutput {
        switch self {
        case .text(let text): .string(text)
        case .number(let number): .integer(Int64(number))
        }
    }
}

/// The headers of a request that repeat something in its body. Each is there once in a proper request.
package struct MCPHeaders: Sendable {
    var version: [String] = []
    var method: [String] = []
    var name: [String] = []

    package init(_ request: HTTPRequest) {
        for index in 0..<request.headers.count {
            let value = request.headers.valueString(at: index)
            switch request.headers.nameString(at: index).lowercased() {
            case "mcp-protocol-version": version.append(value)
            case "mcp-method": method.append(value)
            case "mcp-name": name.append(value)
            default: break
            }
        }
    }

    init(version: [String] = [], method: [String] = [], name: [String] = []) {
        (self.version, self.method, self.name) = (version, method, name)
    }
}

/// A message that can't be answered with a result.
package struct MCPError: Error, Sendable {
    package enum Code: Int64, Sendable {
        case unreadable = -32700
        case invalidRequest = -32600
        case unknownMethod = -32601
        case invalidParameters = -32602
        case headerMismatch = -32020
        case unsupportedVersion = -32022
    }

    package let code: Code
    /// Never repeats anything from the request.
    package let message: String
    package let id: MCPRequestID?
    package let status: Int
    /// The version that was asked for, if it is the problem.
    let requestedVersion: String?

    init(_ code: Code, _ message: String, id: MCPRequestID? = nil, status: Int = 400, requestedVersion: String? = nil) {
        self.code = code
        self.message = message
        self.id = id
        self.status = status
        self.requestedVersion = requestedVersion
    }

    package var json: JSONOutput {
        var error: [JSONOutput.Member] = [.init("code", .integer(code.rawValue)), .init("message", .string(message))]
        if let requestedVersion {
            error.append(.init("data", [
                "supported": .array(MCPVersion.allCases.map { .string($0.rawValue) }), "requested": .string(requestedVersion),
            ]))
        }
        var members: [JSONOutput.Member] = [.init("jsonrpc", "2.0")]
        // Left out if it couldn't be read. The protocol doesn't allow `null`.
        if let id { members.append(.init("id", id.json)) }
        return .object(members + [.init("error", .object(error))])
    }
}

/// One message from a client, checked against the protocol. Only reading: it does nothing and keeps
/// nothing, because the protocol has no sessions.
package enum MCPMessage: Sendable {
    /// Needs no answer, and nothing is done about it.
    case notification
    case request(MCPRequest)
}

package struct MCPRequest: Sendable {
    package enum Method: Sendable, Equatable {
        /// Only in the older version.
        case initialize, ping
        /// Only in the current version.
        case discover
        case listTools
        /// - Parameter arguments: `nil` if there are none.
        case callTool(name: String, arguments: JSONValue?)
    }

    package let id: MCPRequestID
    package let version: MCPVersion
    package let method: Method

    /// The answer, with what this version asks for in every result.
    package func answer(_ result: [JSONOutput.Member], server: MCPServer) -> JSONOutput {
        var result = result
        if version == .current {
            result = [.init("resultType", "complete")] + result
                + [.init("_meta", ["io.modelcontextprotocol/serverInfo": server.json])]
        }
        return ["jsonrpc": "2.0", "id": id.json, "result": .object(result)]
    }

    /// The answer to a call of a tool that doesn't exist.
    package var unknownTool: MCPError { MCPError(.invalidParameters, "Unknown tool", id: id, status: 200) }
}

/// How the server names itself.
package struct MCPServer: Sendable {
    let name: String
    let version: String
    let instructions: String

    package init(name: String, version: String, instructions: String) {
        self.name = name
        self.version = version
        self.instructions = instructions
    }

    var json: JSONOutput { ["name": .string(name), "version": .string(version)] }

    /// The result of `initialize`. Clients that ask for a version that isn't known are offered this one,
    /// as the protocol says.
    package var initialized: [JSONOutput.Member] {
        [
            .init("protocolVersion", .string(MCPVersion.older.rawValue)), .init("capabilities", ["tools": [:]]), .init("serverInfo", json),
            .init("instructions", .string(instructions)),
        ]
    }

    /// The result of `server/discover`.
    package var discovered: [JSONOutput.Member] {
        [
            .init("supportedVersions", .array(MCPVersion.allCases.map { .string($0.rawValue) })), .init("capabilities", ["tools": [:]]),
            .init("instructions", .string(instructions)),
        ] + Self.cacheable
    }

    /// For results that are the same for everybody and only change with the program: an hour.
    package static let cacheable: [JSONOutput.Member] = [.init("ttlMs", .integer(3_600_000)), .init("cacheScope", "public")]
}

extension MCPMessage {
    private static let supported = "This server supports " + MCPVersion.allCases.map(\.rawValue).joined(separator: " and ") + "."

    /// Reads the body of a request to the MCP endpoint.
    package static func read(_ body: ByteBuffer, _ headers: MCPHeaders) throws(MCPError) -> MCPMessage {
        let value: JSONValue
        do throws(JSONReader.Failure) {
            let (read, repeated) = try body.withReadableSpan { span throws(JSONReader.Failure) in try JSONReader.read(span) }
            guard repeated.isEmpty else { throw repeated[0] }
            value = read
        } catch {
            throw MCPError(.unreadable, "This isn't JSON that this server reads. The problem is at byte \(error.offset).")
        }
        guard case .object = value.content else {
            throw MCPError(.invalidRequest, "Send one JSON-RPC message as an object. Batches aren't supported.")
        }
        guard case .string(let jsonrpc)? = value["jsonrpc"], jsonrpc == Array("2.0".utf8), case .string(let name)? = value["method"] else {
            throw MCPError(.invalidRequest, "This isn't a JSON-RPC 2.0 request or notification.")
        }
        guard let id = value["id"] else {
            // Its headers aren't defined, but a version that isn't known can't be accepted.
            if let version = headers.version.first, MCPVersion(rawValue: version) == nil { throw unsupported(version, nil) }
            return .notification
        }
        let method = String(decoding: name, as: UTF8.self)
        switch id {
        case .integer(let number): return .request(try request(method, value, headers, .number(number)))
        case .string(let text) where text.count <= MCPRequestID.limit:
            return .request(try request(method, value, headers, .text(String(decoding: text, as: UTF8.self))))
        default: throw MCPError(.invalidRequest, "\"id\" must be a whole number or a text of at most \(MCPRequestID.limit) bytes.")
        }
    }

    private static func request(
        _ method: String, _ message: JSONValue, _ headers: MCPHeaders, _ id: MCPRequestID
    ) throws(MCPError) -> MCPRequest {
        let params = message.member("params")
        if let params {
            guard case .object = params.content else { throw MCPError(.invalidParameters, "\"params\" must be an object.", id: id) }
        }
        let meta = params?.member("_meta")
        let named = meta?["io.modelcontextprotocol/protocolVersion"]

        // The one request that comes before a version is agreed on.
        if method == "initialize", named == nil, headers.version != [MCPVersion.current.rawValue] {
            guard case .string? = params?["protocolVersion"] else {
                throw MCPError(.invalidParameters, "\"protocolVersion\" is missing. \(supported)", id: id, status: 200)
            }
            return MCPRequest(id: id, version: .older, method: .initialize)
        }

        guard headers.version.count == 1 else {
            throw MCPError(.headerMismatch, "The header MCP-Protocol-Version must be there once. \(supported)", id: id)
        }
        if let named {
            guard case .string(let text) = named else {
                throw MCPError(.invalidParameters, "The protocol version in \"_meta\" must be a text.", id: id)
            }
            guard text == Array(headers.version[0].utf8) else {
                throw MCPError(.headerMismatch, "The header MCP-Protocol-Version differs from the version in \"_meta\".", id: id)
            }
        }
        switch MCPVersion(rawValue: headers.version[0]) {
        case nil: throw unsupported(headers.version[0], id)
        case .older?:
            return MCPRequest(id: id, version: .older, method: try older(method, params, id))
        case .current?:
            guard named != nil, case .object? = meta?["io.modelcontextprotocol/clientCapabilities"] else {
                throw MCPError(
                    .invalidParameters, "\"_meta\" must have \"io.modelcontextprotocol/protocolVersion\" and "
                        + "\"io.modelcontextprotocol/clientCapabilities\".", id: id)
            }
            guard headers.method == [method] else {
                throw MCPError(.headerMismatch, "The header Mcp-Method must be there once and match \"method\".", id: id)
            }
            return MCPRequest(id: id, version: .current, method: try current(method, params, headers, id))
        }
    }

    private static func unsupported(_ version: String, _ id: MCPRequestID?) -> MCPError {
        MCPError(.unsupportedVersion, "Unsupported protocol version", id: id, requestedVersion: String(version.prefix(64)))
    }

    private static func older(_ method: String, _ params: JSONValue?, _ id: MCPRequestID) throws(MCPError) -> MCPRequest.Method {
        switch method {
        case "ping": return .ping
        case "tools/list":
            try checkCursor(params, id)
            return .listTools
        case "tools/call": return try call(params, id)
        default: throw MCPError(.unknownMethod, "Method not found", id: id, status: 200)
        }
    }

    private static func current(
        _ method: String, _ params: JSONValue?, _ headers: MCPHeaders, _ id: MCPRequestID
    ) throws(MCPError) -> MCPRequest.Method {
        switch method {
        case "server/discover": return .discover
        case "tools/list":
            try checkCursor(params, id)
            return .listTools
        case "tools/call":
            let call = try call(params, id)
            guard case .callTool(let name, _) = call, headers.name.count == 1, plain(headers.name[0]) == Array(name.utf8) else {
                throw MCPError(.headerMismatch, "The header Mcp-Name must be there once and match the tool's name.", id: id)
            }
            return call
        default: throw MCPError(.unknownMethod, "Method not found", id: id, status: 404)
        }
    }

    /// The list of tools has one page, so no mark was ever given out.
    private static func checkCursor(_ params: JSONValue?, _ id: MCPRequestID) throws(MCPError) {
        if params?.member("cursor") != nil { throw MCPError(.invalidParameters, "This cursor isn't valid.", id: id, status: 200) }
    }

    private static func call(_ params: JSONValue?, _ id: MCPRequestID) throws(MCPError) -> MCPRequest.Method {
        guard case .string(let name)? = params?["name"] else {
            throw MCPError(.invalidParameters, "\"name\" must be the name of a tool.", id: id, status: 200)
        }
        let arguments = params?.member("arguments")
        if let arguments {
            guard case .object = arguments.content else {
                throw MCPError(.invalidParameters, "\"arguments\" must be an object.", id: id, status: 200)
            }
        }
        return .callTool(name: String(decoding: name, as: UTF8.self), arguments: arguments)
    }

    /// A header's value without the encoding that it may have, or `nil` if that is damaged.
    private static func plain(_ value: String) -> [UInt8]? {
        let (start, end) = ("=?base64?", "?=")
        guard value.hasPrefix(start), value.hasSuffix(end), value.utf8.count >= start.utf8.count + end.utf8.count else { return Array(value.utf8) }
        var decoder = TransferDecoder(.base64)
        var bytes = ByteBuffer()
        ByteBuffer(bytes: value.dropFirst(start.count).dropLast(end.count).utf8).withReadableSpan { decoder.decode($0, into: &bytes) }
        decoder.finish(into: &bytes)
        return decoder.isDamaged ? nil : bytes.withReadableSpan { span in span.indices.map { span[$0] } }
    }
}

extension JSONValue {
    /// The member of an object, or `nil` if there is none or this isn't an object.
    package func member(_ key: StaticString) -> JSONValue? {
        guard case .object(let members) = content else { return nil }
        return members.first { $0.key.elementsEqual(key.description.utf8) }?.value
    }

    package subscript(key: StaticString) -> Content? { member(key)?.content }

    /// An object without one of its members.
    package func removing(_ key: StaticString) -> JSONValue {
        guard case .object(let members) = content else { return self }
        return JSONValue(content: .object(members.filter { !$0.key.elementsEqual(key.description.utf8) }), offset: offset)
    }
}
