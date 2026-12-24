import HTTPCore

extension HTTPStatus {
    static let notFound = HTTPStatus(code: 404)
}

/// What an open event stream waits for.
private enum Wake: Sendable { case event(MailEvent<TestReply>?), heartbeat }

extension HTTPResponse {
    /// A response of PhotonMail's, with a JSON body if there is one. It is never cached.
    static func mail(_ status: HTTPStatus, _ json: String? = nil) -> HTTPResponse {
        var response = HTTPResponse(status: status)
        response.headers.append(.cacheControl, "no-store")
        response.headers.append(.xContentTypeOptions, "nosniff")
        if let json {
            response.headers.append(.contentType, "application/json")
            response.body = .bytes(ByteBuffer(bytes: json.utf8))
        }
        return response
    }

    /// Without a valid token. The same for every request, so it doesn't tell a missing token from a
    /// wrong or revoked one, nor whether the path exists.
    static var unauthorized: HTTPResponse {
        var response = mail(HTTPStatus(code: 401), #"{"error":"unauthorized"}"#)
        response.headers.append(.wwwAuthenticate, "Bearer")
        return response
    }

    static func refusal(_ refusal: HandOffRefusal) -> HTTPResponse {
        switch refusal {
        case .full, .closed:
            var response = mail(HTTPStatus(code: 503), #"{"error":"unavailable"}"#)
            response.headers.append(.retryAfter, "1")
            return response
        case .agentLimit: return mail(HTTPStatus(code: 429), #"{"error":"too_many_waiting"}"#)
        case .commandTooLarge: return mail(HTTPStatus(code: 413), #"{"error":"too_large"}"#)
        case .invalidKey: return mail(HTTPStatus(code: 400), #"{"error":"invalid_key"}"#)
        case .unknownAccount: return mail(.notFound)
        }
    }

    /// An agent's events as Server-Sent Events, until the stream or the client ends.
    static func mail<C: Clock>(
        events stream: MailEventStream<TestReply>, clock: C, heartbeat: Duration
    ) -> HTTPResponse where C.Duration == Duration {
        var response = mail(.ok)
        response.headers.append(.contentType, "text/event-stream")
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
                    case .event(nil):
                        return
                    case .event(let event?):
                        try await writer.write(ByteBuffer(bytes: event.serverSentEvent.utf8))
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

extension MailEvent<TestReply> {
    /// The event in the format of the HTML standard, section 9.2. JSON has no raw line breaks, so
    /// the data is always one line.
    var serverSentEvent: String {
        switch self {
        case .opened: "event: opened\ndata: {}\n\n"
        case .refused(.tokenRefused): "event: refused\ndata: {\"reason\":\"token_refused\"}\n\n"
        case .refused(.tooManyStreams): "event: refused\ndata: {\"reason\":\"too_many_streams\"}\n\n"
        case .finished(let id, let outcome): "event: finished\ndata: \(outcome.json(for: id))\n\n"
        case .keyReused(let id): "event: key_reused\ndata: {\"operation\":\"\(id)\"}\n\n"
        }
    }
}

extension MailOutcome<TestReply> {
    func json(for id: OperationID) -> String {
        let result = switch self {
        case .done(let reply): #""outcome":"done","text":\#(jsonString(reply.text))"#
        case .doneReplyTooLarge: #""outcome":"done_reply_too_large""#
        case .failed(let reason): #""outcome":"failed","reason":\#(jsonString(reason))"#
        case .notDone(.tokenRefused): #""outcome":"not_done","reason":"token_refused""#
        case .notDone(.refused(let reason)): #""outcome":"not_done","reason":"refused","detail":\#(jsonString(reason))"#
        case .notDone(.nobodyWaiting): #""outcome":"not_done","reason":"nobody_waiting""#
        case .notDone(.shuttingDown): #""outcome":"not_done","reason":"shutting_down""#
        }
        return "{\"operation\":\"\(id)\",\(result)}"
    }
}

/// `text` as a JSON string with its quotes (RFC 8259 section 7).
func jsonString(_ text: String) -> String {
    var bytes: [UInt8] = [0x22]
    let digits = Array("0123456789abcdef".utf8)
    for byte in text.utf8 {
        switch byte {
        case 0x22, 0x5C: bytes += [0x5C, byte]
        case ..<0x20: bytes += Array("\\u00".utf8) + [digits[Int(byte >> 4)], digits[Int(byte & 15)]]
        default: bytes.append(byte)
        }
    }
    return String(decoding: bytes + [0x22], as: UTF8.self)
}
