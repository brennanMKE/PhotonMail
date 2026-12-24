import Foundation
import HTTPCore
import Testing
@testable import AgentInterface

private let current = "2026-07-28"
private let older = "2025-11-25"
private let meta = #""_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}"#

private func read(_ text: String, _ headers: MCPHeaders = MCPHeaders()) -> Result<MCPMessage, MCPError> {
    do throws(MCPError) { return .success(try MCPMessage.read(ByteBuffer(bytes: text.utf8), headers)) } catch { return .failure(error) }
}

private func request(_ text: String, _ headers: MCPHeaders) throws -> MCPRequest {
    guard case .request(let request) = try read(text, headers).get() else { throw CancellationError() }
    return request
}

private func failure(_ text: String, _ headers: MCPHeaders = MCPHeaders()) -> MCPError? {
    if case .failure(let error) = read(text, headers) { error } else { nil }
}

private func error(_ error: MCPError?) -> [Int] { error.map { [$0.status, Int($0.code.rawValue)] } ?? [] }

@Suite(.timeLimit(.minutes(1))) struct MCPTests {
    private func modern(_ method: String, name: [String] = []) -> MCPHeaders { MCPHeaders(version: [current], method: [method], name: name) }
    private func call(_ params: String = "", method: String = "tools/list") -> String {
        #"{"jsonrpc":"2.0","id":1,"method":"\#(method)","params":{\#(meta)\#(params)}}"#
    }

    @Test func currentRequests() throws {
        let discover = try request(call(method: "server/discover"), modern("server/discover"))
        #expect(discover.version == .current && discover.method == .discover && discover.id == .number(1))
        #expect(try request(call(), modern("tools/list")).method == .listTools)
        for name in ["read_text", "=?base64?cmVhZF90ZXh0?="] {
            let tool = try request(call(#","name":"read_text","arguments":{"a":1}"#, method: "tools/call"), modern("tools/call", name: [name]))
            guard case .callTool("read_text", let arguments?) = tool.method else { return #expect(Bool(false)) }
            #expect(arguments["a"] == .integer(1))
        }
    }

    @Test func currentRequestsNeedMatchingHeaders() {
        let text = call(#","name":"read_text""#, method: "tools/call")
        let cases: [(MCPHeaders, [Int])] = [
            (MCPHeaders(), [400, -32020]), (MCPHeaders(version: [current], name: ["read_text"]), [400, -32020]),
            (MCPHeaders(version: [older], method: ["tools/call"], name: ["read_text"]), [400, -32020]),
            (MCPHeaders(version: [current, current], method: ["tools/call"], name: ["read_text"]), [400, -32020]),
            (modern("tools/list", name: ["read_text"]), [400, -32020]), (modern("Tools/Call", name: ["read_text"]), [400, -32020]),
            (modern("tools/call"), [400, -32020]), (modern("tools/call", name: ["Read_text"]), [400, -32020]),
            (modern("tools/call", name: ["read_text", "read_text"]), [400, -32020]), (modern("tools/call", name: ["=?base64?!?="]), [400, -32020]),
            (modern("tools/call", name: ["=?base64?="]), [400, -32020]),
        ]
        for (headers, expected) in cases { #expect(error(failure(text, headers)) == expected, "\(headers)") }
    }

    @Test func versionsThatAreNotKnown() throws {
        let text = call().replacing(current, with: "2099-01-01")
        let problem = try #require(failure(text, MCPHeaders(version: ["2099-01-01"], method: ["tools/list"])))
        let json = problem.json.bytes
        #expect(json.readableView.string(in: json)
            == #"{"jsonrpc":"2.0","id":1,"error":{"code":-32022,"message":"Unsupported protocol version","data":{"supported":["2026-07-28","2025-11-25"],"requested":"2099-01-01"}}}"#)
        #expect(problem.status == 400)
        #expect(error(failure(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#, MCPHeaders(version: ["2025-03-26"]))) == [400, -32022])
        #expect(error(failure(#"{"jsonrpc":"2.0","method":"notifications/x"}"#, MCPHeaders(version: ["1"]))) == [400, -32022])
    }

    @Test func olderRequests() throws {
        for version in [older, "2024-11-05", "x"] {
            let start = #"{"jsonrpc":"2.0","id":"a","method":"initialize","params":{"protocolVersion":"\#(version)","capabilities":{},"clientInfo":{"name":"n","version":"1"}}}"#
            let request = try request(start, MCPHeaders())
            #expect(request.version == .older && request.method == .initialize && request.id == .text("a"))
        }
        let headers = MCPHeaders(version: [older])
        #expect(try request(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#, headers).method == .ping)
        #expect(try request(#"{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}"#, headers).method == .listTools)
        #expect(try request(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"x"}}"#, headers).method == .callTool(name: "x", arguments: nil))
        // Each version has its own methods.
        #expect(error(failure(#"{"jsonrpc":"2.0","id":2,"method":"server/discover"}"#, headers)) == [200, -32601])
        #expect(error(failure(call(method: "ping"), modern("ping"))) == [404, -32601])
        #expect(error(failure(call(method: "initialize"), modern("initialize"))) == [404, -32601])
        #expect(error(failure(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#)) == [400, -32020])
        #expect(error(failure(#"{"jsonrpc":"2.0","id":2,"method":"initialize"}"#)) == [200, -32602])
    }

    @Test func messagesThatAreNotRequests() throws {
        for text in [#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#, #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}"#] {
            guard case .notification = try read(text, MCPHeaders(version: [older])).get() else { return #expect(Bool(false)) }
        }
        let invalid = [
            "[]", "1", "null", #""a""#, "{}", #"[{"jsonrpc":"2.0","id":1,"method":"ping"}]"#, #"{"id":1,"method":"ping"}"#,
            #"{"jsonrpc":"1.0","id":1,"method":"ping"}"#, #"{"jsonrpc":2.0,"id":1,"method":"ping"}"#, #"{"jsonrpc":"2.0","id":1}"#,
            #"{"jsonrpc":"2.0","id":1,"result":{}}"#, #"{"jsonrpc":"2.0","id":1,"method":1}"#, #"{"jsonrpc":"2.0","id":null,"method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":true,"method":"ping"}"#, #"{"jsonrpc":"2.0","id":[1],"method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":"\#(String(repeating: "x", count: 257))","method":"ping"}"#,
        ]
        for text in invalid {
            let problem = try #require(failure(text, MCPHeaders(version: [older])), "\(text)")
            #expect(problem.status == 400 && problem.id == nil)
            // A fraction isn't read at all.
            #expect(problem.code == (text.contains("2.0,") ? .unreadable : .invalidRequest), "\(text)")
        }
    }

    @Test func textThatIsNotReadableJSON() throws {
        let deep = String(repeating: "[", count: 100_000)
        for text in ["", "{", "{'a':1}", #"{"a":1}x"#, #"{"a":1,"a":2}"#, deep, #"{"id":99999999999999999999}"#, "\u{FEFF}{}", #"{"a":"\ud800"}"#] {
            let problem = try #require(failure(text), "\(text.prefix(20))")
            #expect(problem.status == 400 && problem.code == .unreadable && problem.id == nil)
        }
    }

    @Test func parametersAreChecked() {
        let headers = MCPHeaders(version: [older])
        for params in ["[]", "1", #"{"cursor":"x"}"#, #"{"cursor":null}"#] {
            let text = #"{"jsonrpc":"2.0","id":1,"method":"tools/list","params":\#(params)}"#
            #expect(failure(text, headers)?.code == .invalidParameters, "\(params)")
        }
        for params in ["{}", #"{"name":1}"#, #"{"name":"a","arguments":[]}"#, #"{"name":"a","arguments":null}"#] {
            let text = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":\#(params)}"#
            #expect(error(failure(text, headers)) == [200, -32602], "\(params)")
        }
        // The current version says these with every request.
        for part in ["", #""_meta":{}"#, #""_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}"#,
                     #""_meta":{"io.modelcontextprotocol/protocolVersion":1}"#,
                     #""_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":[]}"#] {
            let text = #"{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{\#(part)}}"#
            #expect(error(failure(text, modern("tools/list"))) == [400, -32602], "\(part)")
        }
    }

    /// The error never repeats text from the request, except the version, which is escaped and cut.
    @Test func errorsDoNotEcho() throws {
        let text = call(method: "evil\\u202e").replacing(current, with: "evil")
        let problem = try #require(failure(text, MCPHeaders(version: ["evil"], method: ["evil"])))
        #expect(problem.code == .unsupportedVersion && !problem.message.contains("evil"))
        let long = String(repeating: "x", count: 1000)
        let cut = try #require(failure(#"{"jsonrpc":"2.0","method":"a"}"#, MCPHeaders(version: [long])))
        #expect(cut.json.bytes.readableBytes < 400)
    }
}
