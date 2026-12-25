import AuditLog
import Foundation
import HTTPCore
import MailCore
import MailTestSupport
@testable import Outbox
import Policy
import Synchronization
import Testing
@testable import PhotonMail

private let original = """
    From: Bob <bob@example.com>
    To: ann@example.com
    Cc: carol@example.org
    Subject: Boat
    Message-ID: <boat@example.com>
    References: <first@example.com>
    """
private let otherAgent = Agent(id: AgentID("bob"), tokenID: "b1")
private let everything: Set<Policy.Action> = [.headers, .read, .send]
private let generalRefusal = "PhotonMail didn't accept this message, and it won't be sent."

private func inWork(_ arguments: String) -> String { #"{"account":"work""# + (arguments == "{}" ? "}" : "," + arguments.dropFirst()) }
private func about(_ id: String) -> String { #"{"submission":"\#(id)"}"# }

extension ReadingServer {
    fileprivate func submit(
        _ arguments: String = SubmittingTests.message, reply: Bool = false, key: String? = nil, as authorization: String? = nil
    ) async throws -> (id: String, outcome: Response) {
        try await command(
            reply ? "submit_reply" : "submit_message", arguments, headers: key.map { ["Idempotency-Key: \($0)"] } ?? [], as: authorization)
    }

    fileprivate func state(_ id: String, as authorization: String? = nil) async throws -> String? {
        let (_, outcome) = try await command("submission_status", about(id), as: authorization)
        let list = (try outcome.json()["result"] as? [String: Any])?["submissions"] as? [[String: Any]]
        return list?.first?["state"] as? String
    }

    /// Asks until the message has this state.
    fileprivate func wait(for state: String, of id: String) async throws {
        while try await self.state(id) != state { try await pause() }
    }

    /// Moves the clock, a second at a time, until `isEnough`. Returns the seconds. On a busy machine there can be
    /// more than needed, never fewer. The clock stands still while `isBusy`.
    @discardableResult
    fileprivate func pass(atMost limit: Int, pausingWhile isBusy: () -> Bool = { false }, until isEnough: () -> Bool) async throws -> Int {
        for second in 0..<limit {
            while isBusy(), !isEnough() { try await pause() }
            for _ in 0..<20 {
                if isEnough() { return second }
                for _ in 0..<50 { await Task.yield() }
            }
            clock.advance(by: .seconds(1))
        }
        #expect(isEnough(), "not within \(limit) s")
        return limit
    }
}

private func result(_ outcome: Response) throws -> [String: Any] {
    try #require(try outcome.json()["result"] as? [String: Any], "\(outcome.text)")
}
private func detail(_ outcome: Response) throws -> String { try #require(try outcome.json()["detail"] as? String, "\(outcome.text)") }

@Suite(.timeLimit(.minutes(1))) struct SubmittingTests {
    static let message = #"{"to":["bob@example.com"],"bcc":["carol@example.org"],"subject":"Boat","text":"Hello\n.dot"}"#
    static let reply = #"{"message":"7.5.INBOX","to":["bob@example.com"],"subject":"Re: Boat","text":"Yes"}"#
    /// Arguments for each command.
    static let examples: [(String, String)] = [
        ("submit_message", message), ("submit_reply", reply), ("submission_status", "{}"),
        ("cancel_submission", #"{"submission":"\#(String(repeating: "0", count: 64))"}"#),
    ]

    private let mails = ["INBOX": [FakeMail(uid: 5, header: original)]]
    private let world = SendingWorld()

    private func direct(_ actions: Set<Policy.Action> = everything, repliesOnly: Bool = false) throws -> Role {
        try makeRole(actions, sending: try makeLimits(.never, repliesOnly: repliesOnly))
    }
    private func approved(to people: [String]? = nil) throws -> Role { try makeRole(everything, sending: try makeLimits(.always, to: people)) }

    // MARK: Sending

    @Test(arguments: [false, true]) func aMessageGoesOutOnce(overMCP: Bool) async throws {
        try await ReadingServer.run(mails, role: try direct(), sending: world) { mail in
            let id: String
            if overMCP {
                let called = try await mail.call("submit_message", inWork(Self.message))
                let text = try toolText(called)
                let value = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
                id = try #require(value["submission"] as? String)
            } else {
                let (operation, outcome) = try await mail.submit()
                id = operation
                let value = try result(outcome)
                #expect(value["submission"] as? String == id && value["submitted"] as? String == "2026-12-24T00:28:00Z")
                #expect(["ready", "sending", "sent"].contains(value["state"] as? String))
            }
            try await mail.wait(for: "sent", of: id)
            if overMCP {
                #expect(try toolText(try await mail.call("submission_status", inWork(about(id)))).contains(#""state":"sent""#))
            }
            let sent = world.server.sent
            #expect(sent.map(\.recipients) == [["bob@example.com", "carol@example.org"]])
            let text = try #require(sent.first?.text)
            #expect(text.contains("From: ann@example.com\nTo: bob@example.com\nSubject: Boat\n") && text.contains("\n\nHello\n..dot"))
            #expect(!text.contains("carol") && !text.contains(id) && !text.contains("In-Reply-To") && !text.contains("References"))
            #expect(try mail.auditSteps() == ["submit allowed", "send allowed", "send done"])
        }
    }

    @Test func aReplyGetsItsThreadFromTheMessage() async throws {
        try await ReadingServer.run(mails, role: try direct(repliesOnly: true), sending: world) { mail in
            let (id, _) = try await mail.submit(Self.reply, reply: true)
            try await mail.wait(for: "sent", of: id)
            let text = try #require(world.server.sent.first?.text)
            #expect(text.contains("In-Reply-To: <boat@example.com>\n"))
            #expect(text.contains("References: <first@example.com> <boat@example.com>\n"))
            let line = try #require(try mail.auditLines().first)
            #expect(line["folder"] as? String == "INBOX" && line["uid"] as? Int == 5)
        }
    }

    @Test func withoutAMessageIDThereIsNoThread() async throws {
        let mails = ["INBOX": [FakeMail(uid: 5, header: "From: bob@example.com\nTo: ann@example.com\nMessage-ID: <a@example.com>\nMessage-ID: <b@example.com>")]]
        try await ReadingServer.run(mails, role: try direct(repliesOnly: true), sending: world) { mail in
            let (id, _) = try await mail.submit(Self.reply, reply: true)
            try await mail.wait(for: "sent", of: id)
            let text = try #require(world.server.sent.first?.text)
            #expect(!text.contains("In-Reply-To") && !text.contains("References"))
        }
    }

    /// Nobody can approve yet, so it waits, and no connection is opened.
    @Test func aMessageThatNeedsApprovalWaits() async throws {
        try await ReadingServer.run(mails, role: try approved(), sending: world) { mail in
            let (id, outcome) = try await mail.submit()
            #expect(try result(outcome)["state"] as? String == "waiting_for_approval")
            #expect(try (result(outcome)["note"] as? String)?.contains("wasn't sent") == true)
            for _ in 0..<30 {
                mail.clock.advance(by: .seconds(10))
                for _ in 0..<50 { await Task.yield() }
            }
            #expect(try await mail.state(id) == "waiting_for_approval")
            #expect(world.server.attempts == 0)
            #expect(try mail.auditSteps() == ["submit allowed"])
        }
    }

    // MARK: The role

    @Test func theRoleDecides() async throws {
        let toEve = Self.message.replacing("carol@example.org", with: "eve@example.net")
        let cases: [(Role, Bool, String, String)] = [
            (try makeRole([.headers, .read]), false, Self.message, #"This role doesn't allow "send"."#),
            (try direct([.headers, .send]), true, Self.reply, #"This role doesn't allow "read"."#),
            (try direct(repliesOnly: true), false, Self.message, "This role can only answer mail. Use submit_reply."),
            (try direct(), false, toEve, "This role can't send to address number 2,"),
            (try makeRole(everything, sending: try makeLimits(.always, to: nil, repliesOnly: true)), true,
             Self.reply.replacing("bob@example.com", with: "eve@example.net"), "Address number 1, counted through to, cc and bcc, isn't in the message"),
            (try makeRole(everything, sending: try SendLimits(recipients: .anyone, repliesOnly: false, approval: .always, recipientsPerMessage: 1)),
             false, Self.message, "This role can send a message to 1 address at most."),
        ]
        for (role, isReply, arguments, text) in cases {
            try await ReadingServer.run(mails, role: role, sending: world) { mail in
                let (_, outcome) = try await mail.submit(arguments, reply: isReply)
                #expect(outcome.text.contains(#""outcome":"not_done","reason":"refused""#))
                #expect(try detail(outcome).hasPrefix(text), "\(outcome.text)")
                let called = try await mail.call(isReply ? "submit_reply" : "submit_message", inWork(arguments))
                #expect(try ReadingServer.toolResult(called).isError && toolText(called) == detail(outcome))
                #expect(try mail.auditSteps().allSatisfy { $0.hasPrefix("submit refused ") } && mail.auditSteps().count == 2)
                let (_, list) = try await mail.command("submission_status")
                #expect(try result(list)["submissions"] as? [String] == [])
            }
        }
        #expect(world.server.attempts == 0)
    }

    /// Whether a message can't be seen or isn't there, the answer is the same, byte for byte.
    @Test func repliesTellNothingAboutHiddenMail() async throws {
        let mails = [FakeMail(uid: 1, header: original), FakeMail(uid: 2, header: original, received: testNow - 90_000)]
        let role = try makeRole(
            everything, folders: .only([folder("INBOX")]), age: .atMost(seconds: 86_400), sending: try makeLimits(.always, to: nil, repliesOnly: true))
        try await ReadingServer.run(["INBOX": mails, "Other": mails], role: role, sending: world) { mail in
            var answers: [Response] = []
            for reference in ["7.99.INBOX", "7.2.INBOX", "7.1.Other", "7.1.Nowhere"] {
                // Whoever isn't in the thread would get another answer, if the message could be seen.
                let arguments = Self.reply.replacing("7.5.INBOX", with: reference).replacing("bob@example.com", with: "eve@example.net")
                var (id, outcome) = try await mail.submit(arguments, reply: true)
                outcome.body = Array(outcome.text.replacing(id, with: "").utf8)
                answers.append(outcome)
            }
            #expect(answers.allSatisfy { $0 == answers[0] } && answers[0].text.contains("Not found, or outside"))
        }
    }

    /// Refusals that aren't about the agent's own role.
    @Test func otherReasonsAreForTheOwner() async throws {
        var world = world
        world.limit = try #require(AccountLimit(recipientsPerDay: 1))
        try await ReadingServer.run(mails, role: try direct(), sending: world) { mail in
            let (_, limited) = try await mail.submit()
            #expect(try detail(limited).hasPrefix(generalRefusal))
            #expect(limited.text.contains("audit log") && !limited.text.contains("limit"))
        }
        world.limit = .standard
        world.outbox.messagesPerAgent = 1
        try await ReadingServer.run(mails, role: try approved(), sending: world) { mail in
            _ = try await mail.submit()
            let (_, full) = try await mail.submit()
            #expect(try detail(full).hasPrefix(generalRefusal))
        }
    }

    // MARK: Between submitting and sending

    /// The message waits for the server, and meanwhile the agent may no longer send.
    @Test(arguments: ["token", "role", "account"]) func whatIsTakenAwayStopsAWaitingMessage(what: String) async throws {
        world.server.set(.fails)
        try await ReadingServer.run(mails, role: try direct(), sending: world) { mail in
            let (id, _) = try await mail.submit()
            try await world.server.waitForAttempts(1)
            switch what {
            case "token": _ = mail.service.revoke(alice.tokenID)
            case "role": mail.roles[alice.id] = try makeRole([.headers])
            default: mail.roles[alice.id] = nil
            }
            world.server.set(.works)
            let steps = { (try? mail.auditSteps()) ?? [] }
            try await mail.pass(atMost: 400) { steps().contains { $0.hasPrefix("send refused") } }
            #expect(world.server.sent.isEmpty)
            if what == "role" { try await mail.wait(for: "not_sent", of: id) }
        }
    }

    @Test func anUnreachableServerIsTriedLessAndLessOften() async throws {
        world.server.set(.fails)
        try await ReadingServer.run(mails, role: try direct(), sending: world) { mail in
            let (id, _) = try await mail.submit()
            try await world.server.waitForAttempts(1)
            var seconds: [Int] = []
            for count in 2...7 { seconds.append(try await mail.pass(atMost: 400) { world.server.attempts >= count }) }
            for (second, wait) in zip(seconds, [10, 20, 40, 80, 120, 120]) { #expect(second >= wait - 1, "\(seconds)") }
            #expect(try await mail.state(id) == "ready")
            #expect(try mail.auditSteps() == ["submit allowed"])
            world.server.set(.works)
            try await mail.pass(atMost: 400) { world.server.sent.count == 1 }
            try await mail.wait(for: "sent", of: id)
        }
    }

    /// Servers lock accounts that try a wrong password too often, also if each try is for another message.
    @Test func aRefusedLoginHoldsBackTheNextMessages() async throws {
        world.server.set(.refusesLogin)
        try await ReadingServer.run(mails, role: try direct(), sending: world) { mail in
            var ids: [String] = []
            for _ in 0..<4 { ids.append(try await mail.submit().id) }
            try await mail.wait(for: "not_sent", of: ids[0])
            var seconds: [Int] = []
            for count in 2...3 { seconds.append(try await mail.pass(atMost: 400, pausingWhile: { world.server.isBusy }) { world.server.logins.count >= count }) }
            for (second, wait) in zip(seconds, [60, 120]) { #expect(second >= wait - 1, "\(seconds)") }
            // It works again, so nothing is held back any more.
            world.server.set(nil)
            try await mail.pass(atMost: 400, pausingWhile: { world.server.isBusy }) { world.server.sent.count == 1 }
            try await mail.wait(for: "sent", of: ids[3])
            let (last, _) = try await mail.submit()
            try await mail.wait(for: "sent", of: last)
        }
    }

    @Test func aConnectionThatNeverOpensIsGivenUp() async throws {
        world.server.set(.hangs)
        try await ReadingServer.run(mails, role: try direct(), sending: world) { mail in
            let (id, _) = try await mail.submit()
            try await world.server.waitForAttempts(1)
            world.server.set(.works)
            let seconds = try await mail.pass(atMost: 400) { world.server.sent.count == 1 }
            #expect(seconds >= 39)
            try await mail.wait(for: "sent", of: id)
        }
    }

    @Test func aMessageExpiresWhileTheServerIsAway() async throws {
        world.server.set(.fails)
        try await ReadingServer.run(mails, role: try direct(), sending: world) { mail in
            let events = try await events(mail)
            let (id, _) = try await mail.submit()
            try await world.server.waitForAttempts(1)
            world.advance(minutes: 16)
            try await mail.pass(atMost: 400) { (try? mail.auditSteps().contains("expire done")) == true }
            _ = try await events.read { $0.contains("event: submission\ndata: {\"submission\":\"\(id)\",\"state\":\"expired\"") }
            world.server.set(.works)
            let end = mail.clock.now.offset + .seconds(30)
            try await mail.pass(atMost: 31) { mail.clock.now.offset >= end }
            #expect(world.server.sent.isEmpty)
        }
    }

    // MARK: What becomes of it

    private func events(_ mail: ReadingServer, as authorization: String? = nil) async throws -> TestClient {
        let client = await mail.connect()
        try await client.send("GET", "/mail/accounts/work/events", headers: [authorization ?? mail.authorization])
        _ = try await client.read { $0.contains("event: opened") }
        return client
    }

    @Test func theOutcomeReachesOnlyItsAgent() async throws {
        let cases: [(FakeSubmissionServer.Fault, String, String, Bool)] = [
            (.dropsAnswer, "unknown", "send unknown", true), (.refusesRecipients, "not_sent", "send failed mailServerRefused", false),
        ]
        for (fault, state, step, wasReceived) in cases {
            let world = SendingWorld()
            world.server.set(fault)
            try await ReadingServer.run(mails, role: try direct(), sending: world) { mail in
                mail.roles[otherAgent.id] = try direct()
                let other = try mail.issueToken(to: otherAgent)
                let (mine, others) = (try await events(mail), try await events(mail, as: other))
                let (id, _) = try await mail.submit()
                let text = try await mine.read { $0.contains("event: submission\ndata: {\"submission\":\"\(id)\",\"state\":\"\(state)\"") }
                #expect(!text.contains(serverWords))
                #expect(try await mail.state(id) == state)
                #expect(try mail.auditSteps().last?.hasPrefix(step) == true)

                // The other agent hears of nothing but its own.
                let (theirs, _) = try await mail.command("submission_status", as: other)
                let heard = try await others.read { $0.contains(theirs) && $0.hasSuffix("\n\n\r\n") }
                #expect(!heard.contains(id) && !heard.contains("event: submission"))

                // Never tried again.
                #expect(world.server.sent.count == (wasReceived ? 1 : 0))
                try await mail.pass(atMost: 40) { mail.clock.now.offset >= .seconds(30) }
                #expect(world.server.attempts == 1)
            }
        }
    }

    /// Another agent's submission and one that never was look the same.
    @Test func agentsOnlySeeTheirOwn() async throws {
        try await ReadingServer.run(mails, role: try approved(), sending: world) { mail in
            mail.roles[otherAgent.id] = try approved()
            let other = try mail.issueToken(to: otherAgent)
            let (id, _) = try await mail.submit()
            for name in ["submission_status", "cancel_submission"] {
                var answers: [Response] = []
                for submission in [id, String(repeating: "0", count: 64)] {
                    var (operation, outcome) = try await mail.command(name, about(submission), as: other)
                    outcome.body = Array(outcome.text.replacing(operation, with: "").utf8)
                    answers.append(outcome)
                }
                #expect(answers[0] == answers[1] && answers[0].text.contains("You have no such submission."))
            }
            let (_, list) = try await mail.command("submission_status", as: other)
            #expect(try result(list)["submissions"] as? [String] == [])
            #expect(try await mail.state(id) == "waiting_for_approval")
            #expect(try mail.auditSteps() == ["submit allowed"])
        }
    }

    // MARK: Cancelling

    @Test func aWaitingMessageIsCancelled() async throws {
        try await ReadingServer.run(mails, role: try approved(), sending: world) { mail in
            let (id, _) = try await mail.submit()
            // Taking something back needs no right to send.
            mail.roles[alice.id] = try makeRole([.headers])
            for _ in 0..<2 {
                let (_, outcome) = try await mail.command("cancel_submission", about(id))
                #expect(try result(outcome)["state"] as? String == "cancelled")
            }
            #expect(try mail.auditSteps() == ["submit allowed", "cancel done"])
        }
    }

    @Test(arguments: [true, false]) func cancellingWhileItIsBeingSent(inTime: Bool) async throws {
        world.server.set(inTime ? .holdsData : .holdsAnswer)
        try await ReadingServer.run(mails, role: try direct(), sending: world) { mail in
            let (id, _) = try await mail.submit()
            try await world.server.waitUntilHolding()
            #expect(try await mail.state(id) == "sending")
            let (_, outcome) = try await mail.command("cancel_submission", about(id))
            #expect(try result(outcome)["state"] as? String == "sending")
            #expect(try (result(outcome)["note"] as? String)?.contains("held back if") == true)
            world.server.release()
            try await mail.wait(for: inTime ? "cancelled" : "sent", of: id)
            #expect(world.server.sent.count == (inTime ? 0 : 1))
        }
    }

    @Test func aMessageCancelledWhileConnectingIsNotSent() async throws {
        world.server.set(.fails)
        try await ReadingServer.run(mails, role: try direct(), sending: world) { mail in
            let (id, _) = try await mail.submit()
            try await world.server.waitForAttempts(1)
            let (_, outcome) = try await mail.command("cancel_submission", about(id))
            #expect(try result(outcome)["state"] as? String == "cancelled")
            world.server.set(.works)
            let end = mail.clock.now.offset + .seconds(30)
            try await mail.pass(atMost: 31) { mail.clock.now.offset >= end }
            #expect(world.server.sent.isEmpty && world.server.attempts == 1)
        }
    }

    // MARK: The same again

    @Test func aRepeatedKeyIsNeverSentTwice() async throws {
        try await ReadingServer.run(mails, role: try direct(), sending: world) { mail in
            let (id, _) = try await mail.submit(key: "k")
            try await mail.wait(for: "sent", of: id)
            let (again, _) = try await mail.submit(key: "k")
            #expect(again == id)
            let withKey = inWork(#"{"idempotencyKey":"k","# + Self.message.dropFirst())
            #expect(try toolText(try await mail.call("submit_message", withKey)).contains(id))

            // The hand-off forgets it after 15 minutes. The submission is still known.
            mail.clock.advance(by: .seconds(16 * 60))
            while try await mail.request("GET", "/mail/accounts/work/operations/\(id)").status != 404 { try await pause() }
            let (late, outcome) = try await mail.submit(key: "k")
            #expect(late == id)
            #expect(try result(outcome)["state"] as? String == "sent")
            #expect(world.server.sent.count == 1)
            mail.clock.advance(by: .seconds(16 * 60))
            while try await mail.request("GET", "/mail/accounts/work/operations/\(id)").status != 404 { try await pause() }
            let (_, other) = try await mail.submit(Self.message.replacing("Hello", with: "Bye"), key: "k")
            #expect(try detail(other).contains("This key was used for another message."))
            #expect(world.server.sent.count == 1)

            // Without a key it is another message.
            let (new, _) = try await mail.submit()
            try await mail.wait(for: "sent", of: new)
            #expect(world.server.sent.count == 2 && world.server.sent[0].text != world.server.sent[1].text)
        }
    }

    // MARK: Nobody waits

    /// The mail server holds on to the message, and everything else goes on.
    @Test func requestsDoNotWaitForSending() async throws {
        world.server.set(.holdsAnswer)
        try await ReadingServer.run(mails, role: try direct(), sending: world) { mail in
            _ = try await mail.submit()
            try await world.server.waitUntilHolding()
            let (second, outcome) = try await mail.submit()
            #expect(try result(outcome)["state"] as? String == "ready")
            let (_, read) = try await mail.command("read_text", #"{"message":"7.5.INBOX"}"#)
            #expect(read.text.contains(#""outcome":"done""#))
            // One at a time for an account.
            #expect(world.server.attempts == 1)
            world.server.set(nil)
            world.server.release()
            try await mail.wait(for: "sent", of: second)
        }
    }

    // MARK: Accounts that can't send

    @Test func withoutSendingEverythingIsRefused() async throws {
        try await ReadingServer.run(mails, role: try direct()) { mail in
            for (name, arguments) in Self.examples {
                let (_, outcome) = try await mail.command(name, arguments)
                #expect(outcome.text.contains(#""outcome":"not_done""#) && outcome.text.contains("This account can't send mail."), "\(name)")
            }
        }
    }

    @Test func withoutALedgerNothingIsSent() async throws {
        try await ReadingServer.run(mails, role: try direct(), sending: world) { mail in
            // At the start, the ledger is read and written anew with the same counts. Deleting it in between wouldn't hold.
            _ = try await #require(mail.background.ledger).status()
            try FileManager.default.removeItem(atPath: mail.logFolder + "/ledger/ledger")
            let (_, outcome) = try await mail.submit()
            // Refused at once, or held back later: it is never made again.
            if outcome.text.contains("not_done") { #expect(try detail(outcome).hasPrefix(generalRefusal)) }
            #expect(world.server.sent.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: mail.logFolder + "/ledger/ledger"))
        }
    }

    // MARK: Shutting down

    @Test func shuttingDownWaitsForTheResult() async throws {
        world.server.set(.holdsAnswer)
        try await ReadingServer.run(mails, role: try direct(), sending: world, stopping: { mail in
            // All connections are closed, and a second message isn't started.
            while mail.service.handOff.isOpen || mail.server.openConnectionCount > 0 { try await pause() }
            for _ in 0..<500 { await Task.yield() }
            #expect(try mail.auditSteps().filter { $0.hasPrefix("send") } == ["send allowed"])
            world.server.release()
            while try !mail.auditSteps().contains("send done") { try await pause() }
        }) { mail in
            _ = try await mail.submit()
            try await world.server.waitUntilHolding()
            _ = try await mail.submit()
        }
        #expect(world.server.attempts == 1 && world.server.sent.count == 1)
    }

    /// The server ends with an error, and the sender still gets to finish.
    @Test func aServerThatFailsBreaksNothingOff() async throws {
        struct Failure: Error {}
        final class SlowSender: BackgroundSender {
            let stopped = BoundedAsyncQueue<Void>(capacity: 1)
            let wasCancelled = Mutex<Bool?>(nil)
            func stop() { _ = stopped.trySend(()) }
            func run() async {
                _ = await stopped.next()
                for _ in 0..<100 { await Task.yield() }
                wasCancelled.withLock { $0 = Task.isCancelled }
            }
        }
        let sender = SlowSender()
        let folder = FileManager.default.temporaryDirectory.path + "/background-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let background = MailBackground(log: AuditLog(folder: folder), ledger: nil, sender: sender)
        await #expect(throws: Failure.self) { try await background.run { throw Failure() } }
        #expect(sender.wasCancelled.withLock { $0 } == false)
    }

    @Test func shuttingDownWaitsNoLongerThanItsLimit() async throws {
        world.server.set(.holdsAnswer)
        try await ReadingServer.run(mails, role: try direct(), sending: world, stopping: { mail in
            while mail.service.handOff.isOpen { try await pause() }
            let steps = { (try? mail.auditSteps()) ?? [] }
            let seconds = try await mail.pass(atMost: 400) { steps().contains("send unknown") }
            #expect((9...60).contains(seconds))
            world.server.release()
        }) { mail in
            _ = try await mail.submit()
            try await world.server.waitUntilHolding()
        }
    }

    @Test func shuttingDownDoesNotWaitForAConnection() async throws {
        world.server.set(.hangs)
        try await ReadingServer.run(mails, role: try direct(), sending: world) { mail in
            _ = try await mail.submit()
            try await world.server.waitForAttempts(1)
        }
        // The clock never moved.
        #expect(world.server.sent.isEmpty)
    }
}

/// The list of submissions by itself.
@Suite struct SubmissionsTests {
    private final class Time: Sendable { let now = Mutex(Duration.zero) }
    private let time = Time()
    private let submissions: Submissions
    private let account = try! AccountName("work")

    init() { submissions = Submissions { [time] in time.now.withLock { $0 } } }

    private func add(_ ending: Outbox.Progress.Ending?, of agent: AgentID = alice.id) -> OperationID {
        let id = OperationID.random()
        #expect(submissions.start(.init(id: id.words, content: .one, submitted: 0), of: agent, in: account) == .new)
        if let ending { submissions.note(.ended(ending), of: id) }
        return id
    }

    @Test func memoryIsLimited() {
        let sent = add(.sent), unknown = add(.unknown), waiting = add(nil), theirs = add(.cancelled, of: AgentID("bob"))
        let first = add(.notSent)
        for number in 0..<1000 { _ = add([.notSent, .expired, .cancelled, .rejected][number % 4]) }
        #expect(submissions.count == Submissions.unsentPerAgent + 4)
        #expect(submissions.report(first, of: alice.id, in: account) == nil)
        for id in [sent, unknown, waiting] { #expect(submissions.report(id, of: alice.id, in: account) != nil) }
        #expect(submissions.report(theirs, of: AgentID("bob"), in: account)?.state == .cancelled)
        #expect(submissions.takeNews().count == Submissions.newsLimit)

        let list = submissions.reports(of: alice.id, in: account)
        #expect(list.submissions.count == SubmissionList.limit && list.omitted == 3)

        time.now.withLock { $0 = Submissions.lifetime }
        let new = add(nil)
        #expect(submissions.count == 2)
        #expect([waiting, new].allSatisfy { submissions.report($0, of: alice.id, in: account)?.state == .waitingForApproval })
    }

    @Test func theFirstEndingStays() {
        let id = add(.sent)
        submissions.note(.ready(OutboxID()), of: id)
        submissions.note(.ended(.cancelled), of: id)
        #expect(submissions.report(id, of: alice.id, in: account)?.state == .sent)
        #expect(submissions.takeNews().count == 1)
        #expect(submissions.nextReady(in: account) == nil && !submissions.startSending(id))
        #expect(submissions.startCancelling(id, of: alice.id, in: account) == nil)
    }

    @Test func aStampDependsOnlyOnTheOperationAndTheTime() throws {
        let sender = try OutgoingMailbox(address: "ann@example.com")
        let request = try SubmissionRequest(to: [try OutgoingMailbox(address: "bob@example.com")], subject: "Hi", text: "é")
        func bytes(_ id: OperationID) throws -> [UInt8] {
            let writer = try MessageWriter(request.message(from: sender, thread: nil), stamp: try MessageStamp(for: id, at: 5, from: sender))
            return Array("\(writer.size) \(try MessageStamp(for: id, at: 5, from: sender))".utf8)
        }
        let id = OperationID.random()
        #expect(try bytes(id) == bytes(id) && bytes(id) != bytes(.random()))
        #expect(!String(decoding: try bytes(id), as: UTF8.self).contains("\(id)"))
    }

    @Test func differentRequestsHaveDifferentFingerprints() throws {
        func make(_ to: [String], _ bcc: [String] = [], _ subject: String = "a", _ text: String = "b", _ original: MailReference? = nil) throws -> SIMD8<UInt32> {
            try SubmissionRequest(
                to: to.map { try OutgoingMailbox(address: $0) }, bcc: bcc.map { try OutgoingMailbox(address: $0) }, subject: subject, text: text, answering: original
            ).fingerprint
        }
        let (x, y) = ("x@example.com", "y@example.com")
        let all = try [make([x]), make([y]), make([x, y]), make([x], [y]), make([x], [], "ab", ""), make([x], [], "", "ab"), make([x], [], "a", "b", reference(1)),
                       make([x], [], "a", "b", reference(2))]
        #expect(Set(all).count == all.count)
        #expect(try make([x], [y]) == make([x], [y]))
    }
}
