import AgentInterface
import Foundation
import HTTPCore
import MailTestSupport
import Testing
@testable import PhotonMail

/// Checks values against the few parts of JSON Schema that docs/openapi.json uses. Any other part is a
/// failure, so that nothing is skipped without notice.
private struct Schemas {
    let all: [String: [String: Any]]

    func problems(_ value: Any, _ schema: [String: Any], at path: String = "$") -> [String] {
        var problems: [String] = []
        for (word, rule) in schema {
            switch word {
            case "$ref":
                let name = String((rule as! String).split(separator: "/").last!)
                guard let schema = all[name] else { return ["no schema \(name)"] }
                problems += self.problems(value, schema, at: path)
            case "oneOf":
                let found = (rule as! [[String: Any]]).map { self.problems(value, $0, at: path) }
                if found.count(where: \.isEmpty) != 1 { problems.append("\(path) isn't exactly one of these: \(found)") }
            case "const": if (value as! NSObject) != (rule as! NSObject) { problems.append("\(path) isn't \(rule)") }
            case "enum": if !(rule as! [NSObject]).contains(value as! NSObject) { problems.append("\(path) isn't in \(rule)") }
            case "type":
                let fits = switch rule as! String {
                case "object": value is [String: Any]
                case "array": value is [Any]
                case "string": value is String
                case "integer": value is Int
                default: false
                }
                if !fits { problems.append("\(path) isn't of type \(rule)") }
            case "minimum": if (value as? Int).map({ $0 < rule as! Int }) ?? false { problems.append("\(path) is too small") }
            case "pattern":
                if let text = value as? String, text.range(of: rule as! String, options: .regularExpression) == nil { problems.append("\(path) has another form") }
            case "items":
                for (index, element) in ((value as? [Any]) ?? []).enumerated() { problems += self.problems(element, rule as! [String: Any], at: "\(path)[\(index)]") }
            case "properties":
                let known = rule as! [String: [String: Any]]
                for (key, member) in (value as? [String: Any]) ?? [:] {
                    guard let schema = known[key] else {
                        problems.append("\(path).\(key) isn't documented")
                        continue
                    }
                    problems += self.problems(member, schema, at: "\(path).\(key)")
                }
            case "required":
                for key in rule as! [String] where (value as? [String: Any])?[key] == nil { problems.append("\(path).\(key) is missing") }
            case "additionalProperties", "description": break
            default: problems.append("the test doesn't know \(word)")
            }
        }
        return problems
    }
}

/// docs/openapi.json against the program.
@Suite(.timeLimit(.minutes(1))) struct OpenAPITests {
    private let document: [String: Any]
    private let paths: [String: [String: [String: Any]]]
    private let schemas: Schemas

    init() throws {
        let file = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../docs/openapi.json")
        document = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        paths = try #require(document["paths"] as? [String: [String: [String: Any]]])
        schemas = Schemas(all: try #require((document["components"] as? [String: Any])?["schemas"] as? [String: [String: Any]]))
    }

    @Test func pathsAndMethodsAreTheRealOnes() {
        #expect(document["openapi"] as? String == "3.1.0")
        var expected: [String: String] = [:]
        for route in Route.allCases where route != .mcp {
            for form in route == .command ? ReadingForm.allCases.map(\.rawValue) : [""] {
                expected[route.rawValue.replacing("{command}", with: form)] = route.method == .post ? "post" : "get"
            }
        }
        #expect(paths.mapValues { $0.keys.joined(separator: ",") } == expected)
    }

    @Test func argumentsAreTheRealOnes() throws {
        for form in ReadingForm.allCases {
            let body = paths["/accounts/{account}/commands/\(form.rawValue)"]?["post"]?["requestBody"] as? [String: Any]
            let schema = ((body?["content"] as? [String: Any])?["application/json"] as? [String: Any])?["schema"]
            let bytes = form.schema().bytes
            let real = try JSONSerialization.jsonObject(with: Data(bytes.readableView.string(in: bytes).utf8))
            #expect(try #require(schema as? NSDictionary) == (real as? NSDictionary), "\(form)")
        }
    }

    /// Every status that is documented is one that the program gives, and the other way round. Every body
    /// follows its schema, without a field that isn't documented.
    @Test func responsesAreTheRealOnes() async throws {
        var seen: [String: Set<String>] = [:]
        func check(_ response: Response, _ method: String, _ path: String) throws {
            let status = String(response.status)
            seen["\(method) \(path)", default: []].insert(status)
            let documented = try #require((paths[path]?[method]?["responses"] as? [String: [String: Any]])?[status], "\(method) \(path): \(status)")
            guard let content = documented["content"] as? [String: [String: Any]] else { return #expect(response.body.isEmpty) }
            #expect(response.headers["content-type"] == content.keys.first && content.count == 1)
            guard let schema = content["application/json"]?["schema"] as? [String: Any] else { return }
            let problems = schemas.problems(try response.json(), schema)
            #expect(problems.isEmpty, "\(method) \(path): \(problems) in \(response.text.prefix(1000))")
        }

        let hostile = FakeMail(
            uid: 6, header: "From: \"x@example.com \u{202E}\" <ann@example.com>\nFrom: b@example.com\nReply-To: c@example.com\nCc: d@example.com\nTo: e@example.com\n"
                + "Date: Wed, 23 Dec 2026 10:00:00 +0000\nSubject: \(String(repeating: "long ", count: 300))\nSubject: other", file: Array("x".utf8))
        let mail = [FakeMail(uid: 5, header: "From: ann@example.com", file: Array("content".utf8)), hostile]
        let command = "/accounts/{account}/commands/", outcome = "/accounts/{account}/operations/{operation}"
        try await ReadingServer.run(["INBOX": mail, "Sent": [], "Trash": [], "Drafts": []], role: try makeRole(everyChange.union([.send]), sending: try makeLimits(.always, to: nil)),
                                sending: SendingWorld()) { mail in
            func get(_ path: String, _ headers: [String] = [], as token: String? = nil) async throws -> Response {
                try await mail.request("GET", "/mail" + path, headers: headers, as: token)
            }
            let (submission, _) = try await mail.command("submit_message", SubmittingTests.message)
            for (name, arguments) in ["submission_status", "cancel_submission"].map({ ($0, #"{"submission":"\#(submission)"}"#) }) {
                let (_, result) = try await mail.command(name, arguments)
                #expect(result.text.contains(#""outcome":"done""#))
                try check(result, "get", outcome)
            }
            let examples = AgentHTTPTests.results.map { ($0.name, $0.arguments) } + SubmittingTests.examples + [WatchingTests.example]
            for (name, arguments) in examples + examples.map({ ($0.0, $0.1.replacing("7.5.", with: "7.6.")) }) {
                let path = "/mail/accounts/work/commands/\(name)"
                let accepted = try await mail.request("POST", path, headers: [MailServer.json], body: arguments)
                try check(accepted, "post", command + name)
                let (id, result) = try await mail.command(name, arguments)
                try check(result, "get", outcome)
                if name == "get_attachment" { try check(try await get("/accounts/work/operations/\(id)/content"), "get", outcome + "/content") }
                for (headers, body) in [([MailServer.json], "{"), ([MailServer.json], #"{"x":1}"#), ([MailServer.json, "Idempotency-Key:"], arguments),
                                        ([], "{}"), ([MailServer.json], String(repeating: " ", count: 65_537)), ([MailServer.json, "Origin: null"], "{}")] {
                    try check(try await mail.request("POST", path, headers: headers, body: body), "post", command + name)
                }
                try check(try await mail.request("POST", path, body: "{}", as: "X: y"), "post", command + name)
                try check(try await mail.request("POST", path.replacing("work", with: "x"), body: "{}"), "post", command + name)
            }
            let events = try await mail.openEvents()
            let (_, watching) = try await mail.command("watch_folders", WatchingTests.example.1)
            #expect(watching.text.contains(#""watching":["INBOX"]"#))
            try check(watching, "get", outcome)
            await events.transport.close(.abort)
            let (_, refused) = try await mail.command("read_text", #"{"message":"7.9.INBOX"}"#)
            try check(refused, "get", outcome)
            let (_, failed) = try await mail.command("read_text", #"{"message":"8.9.INBOX"}"#)
            try check(failed, "get", outcome)

            let id = String(repeating: "0", count: 64)
            let gets = [("/status", "/status"), ("/accounts", "/accounts"), ("/accounts/work/events", "/accounts/{account}/events"),
                        ("/accounts/work/operations/\(id)", outcome), ("/accounts/work/operations/\(id)/content", outcome + "/content")]
            for (path, documented) in gets {
                if !path.hasSuffix("events") { try check(try await get(path), "get", documented) }
                if path.contains("work") { try check(try await get(path.replacing("work", with: "x")), "get", documented) }
                try check(try await get(path, as: "X: y"), "get", documented)
                try check(try await get(path, ["Origin: null"]), "get", documented)
            }
        }

        // The states of the hand-off, which the names below have in common with every command.
        var limits = HandOffLimits()
        (limits.places, limits.placesPerAgent) = (2, 1)
        try await MailServer.run(limits: limits) { mail in
            let events = "/accounts/{account}/events"
            func post(_ name: String) async throws -> Response {
                let path = "/mail/accounts/work/commands/\(name)"
                let arguments = (AgentHTTPTests.results.map { ($0.name, $0.arguments) } + SubmittingTests.examples + [WatchingTests.example]).first { $0.0 == name }!.1
                return try Response(Array(try await mail.request("POST", path, headers: [MailServer.json], body: arguments).utf8))
            }
            func get(_ path: String) async throws -> Response { try Response(Array(try await mail.request("GET", "/mail" + path).utf8)) }
            let stream = try await mail.openEvents()
            _ = try await mail.submit("stall")
            while mail.worker.performed.withLock({ $0 }) == 0 { await Task.yield() }
            _ = try await mail.submit("waiting")
            for form in ReadingForm.allCases { try check(try await post(form.rawValue), "post", command + form.rawValue) }
            try check(try await get("/accounts/work/events"), "get", events)
            mail.handOff.shutDown()
            let end = try await stream.read { $0.hasSuffix("0\r\n\r\n") }
            #expect(end.contains("event: finished"))
            seen["get \(events)", default: []].insert("200")
            for form in ReadingForm.allCases { try check(try await post(form.rawValue), "post", command + form.rawValue) }
            try check(try await get("/accounts/work/events"), "get", events)
            try check(try await get("/status"), "get", "/status")
            mail.worker.release()
        }
        for (path, methods) in paths {
            for (method, operation) in methods {
                let documented = Set(try #require(operation["responses"] as? [String: Any]).keys)
                #expect(seen["\(method) \(path)"] == documented, "\(method) \(path)")
            }
        }
    }

    @Test func everyStateIsDocumented() throws {
        for state in SubmissionState.allCases {
            for isCancelling in [false, true] {
                let bytes = ReadingReply.submission(.init(id: .random(), state: state, submitted: testNow, isCancelling: isCancelling)).json.bytes
                let value = try JSONSerialization.jsonObject(with: Data(bytes.readableView.string(in: bytes).utf8))
                #expect(schemas.problems(value, ["$ref": "#/components/schemas/Submission"]).isEmpty)
            }
        }
        let states = ((schemas.all["Submission"]?["properties"] as? [String: [String: Any]])?["state"])?["enum"] as? [String]
        #expect(states == SubmissionState.allCases.map(\.rawValue))
    }

    @Test func everyWatchEventIsDocumented() throws {
        let news: [(WatchNews, String)] = [
            (.started(folder("a\"b")), "WatchedFolder"), (.searchAgain(folder("INBOX")), "WatchedFolder"),
            (.newMail(folder("INBOX"), [reference(5)], omitted: 0), "NewMail"), (.newMail(folder("INBOX"), [reference(5)], omitted: 2), "NewMail"),
            (.ended(folder("INBOX"), .notAllowed), "WatchEnd"), (.ended(folder("INBOX"), .notFound), "WatchEnd"),
            (.ended(folder("INBOX"), .unavailable), "WatchEnd"),
        ]
        let about = paths["/accounts/{account}/events"]?["get"]?["description"] as? String
        for (news, schema) in news {
            let bytes = news.json.bytes
            let value = try JSONSerialization.jsonObject(with: Data(bytes.readableView.string(in: bytes).utf8))
            #expect(schemas.problems(value, ["$ref": "#/components/schemas/\(schema)"]).isEmpty)
            #expect(about?.contains(news.name.description) == true && about?.contains(schema) == true)
        }
    }

    /// Outcomes that take a special moment, and every word that the code has for them.
    @Test func everyOutcomeIsDocumented() throws {
        let outcomes: [MailOutcome<ReadingReply>] = [
            .doneReplyTooLarge, .failed("x"), .uncertain("x"), .notDone(.tokenRefused), .notDone(.refused("x")), .notDone(.failed("x")), .notDone(.nobodyWaiting), .notDone(.shuttingDown),
        ]
        for outcome in outcomes {
            let bytes = outcome.json(for: .random()).bytes
            let value = try JSONSerialization.jsonObject(with: Data(bytes.readableView.string(in: bytes).utf8))
            #expect(schemas.problems(value, ["$ref": "#/components/schemas/Outcome"]).isEmpty)
        }
        #expect(!schemas.problems(["operation": "x", "outcome": "done"], ["$ref": "#/components/schemas/Outcome"]).isEmpty)
    }
}
