import AgentInterface
import HTTPCore

/// What an open event stream waits for.
private enum Wake: Sendable { case event(MailEvent<ReadingReply>?), heartbeat }

extension HTTPResponse {
    /// A response of PhotonMail's. It is never cached, and no browser guesses its type.
    static func mail(_ status: HTTPStatus = .ok) -> HTTPResponse {
        var response = HTTPResponse(status: status)
        response.headers.append(.cacheControl, "no-store")
        response.headers.append(.xContentTypeOptions, "nosniff")
        return response
    }

    /// A long body is written in pieces, while it is sent.
    static func mail(_ status: HTTPStatus = .ok, json: JSONOutput) -> HTTPResponse {
        var response = mail(status)
        response.headers.append(.contentType, "application/json")
        var pieces = JSONPieces(json)
        let first = pieces.next() ?? ByteBuffer()
        guard let second = pieces.next() else {
            response.body = .bytes(first)
            return response
        }
        response.body = .stream(length: nil) { [pieces] writer in
            try await writer.write(first)
            try await writer.write(second)
            try await writer.write(pieces)
        }
        return response
    }

    /// - Parameter detail: what to do about it. Never repeats anything from the request unescaped.
    static func problem(_ status: Int, _ error: JSONOutput, _ detail: String? = nil) -> HTTPResponse {
        mail(HTTPStatus(code: status), json: .object([.init("error", error)] + (detail.map { [.init("detail", .string($0))] } ?? [])))
    }

    /// The same for everything that isn't there or isn't the agent's.
    static var notFound: HTTPResponse { problem(404, "not_found") }

    /// Without a valid token. The same for every request, so it doesn't tell a missing token from a
    /// wrong or revoked one, nor whether the path exists.
    static var unauthorized: HTTPResponse {
        var response = problem(401, "unauthorized")
        response.headers.append(.wwwAuthenticate, "Bearer")
        return response
    }

    static func refusal(_ refusal: HandOffRefusal) -> HTTPResponse {
        switch refusal {
        case .full, .closed:
            var response = problem(503, "unavailable")
            response.headers.append(.retryAfter, "1")
            return response
        case .agentLimit: return problem(429, "too_many_waiting")
        case .commandTooLarge: return problem(413, "too_large")
        case .invalidKey: return problem(400, "invalid_key")
        case .unknownAccount: return notFound
        }
    }

    /// The file as bytes that nothing should open by itself. Its type is never the sender's.
    static func download(_ file: AttachmentContent) -> HTTPResponse {
        var response = mail()
        response.headers.append(.contentType, "application/octet-stream")
        response.headers.append(.contentDisposition, string: disposition(for: file.attachment.name?.untrustedValue ?? "attachment"))
        response.headers.append(.contentSecurityPolicy, "sandbox; default-src 'none'")
        response.body = .bytes(file.content.untrustedValue)
        return response
    }

    /// Both forms of a file name (RFC 6266): with only the safest characters, and in full as UTF-8.
    static func disposition(for name: String) -> String {
        func isPlain(_ byte: UInt8) -> Bool {
            switch byte {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x2E, 0x5F: true
            default: false
            }
        }
        var plain = "", encoded = ""
        for scalar in name.unicodeScalars { plain += scalar.isASCII && isPlain(UInt8(scalar.value)) ? String(scalar) : "_" }
        for byte in name.utf8 {
            let digits = String(byte, radix: 16, uppercase: true)
            encoded += isPlain(byte) ? String(Unicode.Scalar(byte)) : (byte < 16 ? "%0" : "%") + digits
        }
        return "attachment; filename=\"\(plain)\"; filename*=UTF-8''\(encoded)"
    }

    // MARK: Event streams

    /// An agent's events as Server-Sent Events, until the stream or the client ends.
    static func mail<C: Clock>(
        events stream: MailEventStream<ReadingReply>, clock: C, heartbeat: Duration
    ) -> HTTPResponse where C.Duration == Duration {
        .stream(stream, clock, heartbeat) { event, writer in
            switch event {
            case nil: return false
            case .opened: try await writer.write(event: "opened", [:])
            case .refused(.tokenRefused): try await writer.write(event: "refused", ["reason": "token_refused"])
            case .refused(.accountRefused): try await writer.write(event: "refused", ["reason": "account_refused"])
            case .refused(.tooManyStreams): try await writer.write(event: "refused", ["reason": "too_many_streams"])
            case .finished(let id, let outcome): try await writer.write(event: "finished", outcome.json(for: id))
            case .keyReused(let id): try await writer.write(event: "key_reused", ["operation": .string(id.description)])
            case .news(.watch(let news)): try await writer.write(event: news.name, news.json)
            // The only other news there is.
            case .news(let reply): try await writer.write(event: "submission", reply.json)
            }
            return true
        }
    }

    /// The answer to an MCP call, once it is there. If the client leaves first, a read is stopped and a change
    /// goes on.
    static func mail<C: Clock>(
        result stream: MailEventStream<ReadingReply>, of call: MCPRequest, isChange: Bool, clock: C, heartbeat: Duration
    ) -> HTTPResponse where C.Duration == Duration {
        .stream(stream, clock, heartbeat) { event, writer in
            let result: [JSONOutput.Member]
            // Without an outcome nobody may think that nothing was changed.
            let doubt = isChange ? " The change may have been made all the same. Don't repeat it, and tell the user." : ""
            switch event {
            case .finished(let id, let outcome): result = outcome.toolResult(id: id)
            case .refused(.accountRefused): result = MailOutcome.toolProblem("You can't use this account any more." + doubt)
            case .refused: result = MailOutcome.toolProblem("The token isn't valid any more." + doubt)
            case .keyReused: result = MailOutcome.toolProblem("This idempotencyKey was used for another command. Nothing was done.")
            case nil: result = MailOutcome.toolProblem("PhotonMail stopped before there was a result." + doubt)
            // Never sent to the stream of one command.
            case .opened, .news: return true
            }
            try await writer.write(event: "message", call.answer(result, server: MCPTool.server))
            return false
        }
    }

    /// - Parameter write: returns whether more may follow. It gets `nil` if the stream ended before that.
    private static func stream<C: Clock>(
        _ stream: MailEventStream<ReadingReply>, _ clock: C, _ heartbeat: Duration,
        write: @escaping @Sendable (MailEvent<ReadingReply>?, any HTTPBodyWriter) async throws -> Bool
    ) -> HTTPResponse where C.Duration == Duration {
        var response = mail()
        response.headers.append(.contentType, "text/event-stream")
        response.headers.append(name: "x-accel-buffering", value: "no" as StaticString)
        response.body = .stream(length: nil) { writer in
            defer { stream.leave() }
            try await withThrowingTaskGroup(of: Wake.self) { group in
                defer { group.cancelAll() }
                func waitForEvent() { group.addTask { .event(await stream.next()) } }
                func waitForHeartbeat() {
                    group.addTask {
                        try await clock.sleep(until: clock.now.advanced(by: heartbeat), tolerance: nil)
                        return .heartbeat
                    }
                }
                waitForEvent()
                waitForHeartbeat()
                while let wake = try await group.next() {
                    switch wake {
                    case .event(let event):
                        guard try await write(event, writer) else { return }
                        waitForEvent()
                    case .heartbeat:
                        try await writer.write(ByteBuffer(":\n\n"))
                        waitForHeartbeat()
                    }
                }
            }
        }
        return response
    }
}

extension HTTPBodyWriter {
    /// Lets other work on this thread go on between pieces, also while the client takes them quickly.
    fileprivate func write(_ pieces: JSONPieces) async throws {
        var pieces = pieces
        while let piece = pieces.next() {
            await Task.yield()
            try await write(piece)
        }
    }

    /// One event in the format of the HTML standard, section 9.2. JSON has no line breaks here, so the data
    /// is always one line.
    fileprivate func write(event name: StaticString, _ data: JSONOutput) async throws {
        var pieces = JSONPieces(data)
        var buffer = ByteBuffer("event: ")
        buffer.append(name)
        buffer.append("\ndata: ")
        if let first = pieces.next() { buffer.append(first) }
        if let second = pieces.next() {
            try await write(buffer)
            try await write(second)
            try await write(pieces)
            buffer = ByteBuffer()
        }
        buffer.append("\n\n")
        try await write(buffer)
    }
}
