import MailTestSupport
import Foundation
import HTTPCore
import MailCore
@testable import Outbox
import Policy
import Testing
@testable import PhotonMail

/// The same command again, after PhotonMail was started again. Whole conversations over HTTP, with one folder on the disk for all runs.
/// The date is another in each run, so the bytes of the message would be too.
@Suite(.timeLimit(.minutes(1))) final class RepeatedSubmissionTests {
    private let mails = ["INBOX": [FakeMail(uid: 5, header: "From: bob@example.com\nTo: ann@example.com\nMessage-ID: <boat@example.com>")]]
    private let folder: String
    private var ledger: String { folder + "/ledger/ledger" }
    private var runs = 0

    init() async throws {
        folder = try ReadingServer.makeFolder()
        try await ReadingServer.makeLedger(in: folder)
    }
    deinit { try? FileManager.default.removeItem(atPath: folder) }

    private func run(
        _ world: SendingWorld = SendingWorld(), needsApproval: Bool = false, mails: [String: [FakeMail]]? = nil,
        _ body: (ReadingServer) async throws -> Void
    ) async throws {
        runs += 1
        let role = try makeRole([.headers, .read, .send], sending: try makeLimits(needsApproval ? .always : .never))
        // Forward and back.
        let now = testNow + Int64(runs % 2 == 0 ? -40 : 40) * 86_400
        try await ReadingServer.run(mails ?? self.mails, role: role, sending: world, in: folder, now: now, body)
    }

    private func submit(
        _ mail: ReadingServer, _ arguments: String = SubmittingTests.message, reply: Bool = false, key: String? = "k"
    ) async throws -> (id: String, state: String?, text: String) {
        let (id, outcome) = try await mail.command(
            reply ? "submit_reply" : "submit_message", arguments, headers: key.map { ["Idempotency-Key: \($0)"] } ?? [])
        return (id, (try outcome.json()["result"] as? [String: Any])?["state"] as? String, outcome.text)
    }

    private func status(_ mail: ReadingServer, _ id: String) async throws -> String {
        try await mail.command("submission_status", #"{"submission":"\#(id)"}"#).outcome.text
    }

    private func wait(_ mail: ReadingServer, for state: String, of id: String) async throws {
        while try await !status(mail, id).contains(#""state":"\#(state)""#) { try await pause() }
    }

    @Test(arguments: [false, true]) func aSentMessageIsNotSentAgain(isReply: Bool) async throws {
        let arguments = isReply ? SubmittingTests.reply : SubmittingTests.message
        var first = "", submitted = ""
        let world = SendingWorld()
        try await run(world) { mail in
            let sent = try await submit(mail, arguments, reply: isReply)
            first = sent.id
            submitted = try #require(sent.text.firstMatch(of: /"submitted":"[^"]*"/)).output.description
            try await wait(mail, for: "sent", of: first)
        }
        #expect(world.server.sent.count == 1)
        for _ in 0..<2 {
            let next = SendingWorld()
            // The message that was answered may be gone.
            try await run(next, mails: ["INBOX": []]) { mail in
                #expect(try await status(mail, first).contains(#""state":"sent""#))
                let again = try await submit(mail, arguments, reply: isReply)
                #expect(again.id == first && again.state == "sent")
                #expect(again.text.contains(submitted))
            }
            // In a run of its own, or the hand-off would still have the outcome above.
            let last = SendingWorld()
            try await run(last) { mail in
                let other = try await submit(mail, SubmittingTests.message.replacing("Hello", with: "Bye"))
                #expect(other.id == first && other.text.contains("This key was used for another message."))
                #expect(try mail.auditSteps().last == "submit refused alreadyTried")
            }
            #expect(next.server.attempts == 0 && last.server.attempts == 0)
        }
    }

    /// The ledger's file as it was at each step of sending, put back after the program ended: that is what a crash leaves.
    @Test func aCrashAtAnyStepLeadsToTheRightAnswer() async throws {
        let world = SendingWorld()
        world.server.set(.fails)
        var id = ""
        var files: [(state: String?, bytes: Data)] = []
        try await run(world) { mail in
            id = try await submit(mail).id
            try await world.server.waitForAttempts(1)
            // Accepted, and not on its way.
            files.append((nil, try #require(FileManager.default.contents(atPath: ledger))))
            world.server.set(.holdsData)
            world.server.set(.works)
            while world.server.attempts < 2 {
                mail.clock.advance(by: .seconds(1))
                for _ in 0..<50 { await Task.yield() }
            }
            try await world.server.waitUntilHolding()
            // It has a permit, and the server doesn't have it yet.
            files.append(("unknown", try #require(FileManager.default.contents(atPath: ledger))))
            world.server.set(.holdsAnswer)
            world.server.release()
            try await wait(mail, for: "sent", of: id)
            files.append(("sent", try #require(FileManager.default.contents(atPath: ledger))))
        }
        #expect(world.server.sent.count == 1)
        for (state, bytes) in files {
            try bytes.write(to: URL(fileURLWithPath: ledger))
            let next = SendingWorld()
            try await run(next) { mail in
                let again = try await submit(mail)
                #expect(again.id == id)
                if let state { #expect(again.state == state) } else { try await wait(mail, for: "sent", of: id) }
            }
            #expect(next.server.attempts == (state == nil ? 1 : 0), "\(state ?? "waiting")")
        }
    }

    @Test func whatSurelyWasNotSentMayBeSubmittedAgain() async throws {
        let refusing = SendingWorld()
        refusing.server.set(.refusesRecipients)
        try await run(refusing) { mail in try await wait(mail, for: "not_sent", of: try await submit(mail).id) }
        // It waited for the owner when PhotonMail stopped.
        try await run(needsApproval: true) { mail in
            let state = try await submit(mail, key: "w").state
            #expect(state == "waiting_for_approval")
        }
        let world = SendingWorld()
        try await run(world) { mail in
            let other = try await submit(mail, SubmittingTests.message.replacing("Hello", with: "Bye"))
            #expect(other.text.contains("This key was used for another message."))
            for key in ["k", "w"] { try await wait(mail, for: "sent", of: try await submit(mail, key: key).id) }
        }
        #expect(world.server.sent.count == 2)
    }

    @Test func withoutAKeyEachCommandIsNew() async throws {
        var ids: Set<String> = []
        for _ in 0..<2 {
            let world = SendingWorld()
            try await run(world) { mail in
                let (id, _, _) = try await submit(mail, key: nil)
                ids.insert(id)
                try await wait(mail, for: "sent", of: id)
            }
            #expect(world.server.sent.count == 1)
        }
        #expect(ids.count == 2)
    }

    @Test func otherAgentsHearNothingOfIt() async throws {
        var id = ""
        try await run { mail in
            id = try await submit(mail).id
            try await wait(mail, for: "sent", of: id)
        }
        try await run { mail in
            let bob = Agent(id: AgentID("bob"), tokenID: "b1")
            mail.roles[bob.id] = mail.roles[alice.id]
            let token = try mail.issueToken(to: bob)
            let (_, one) = try await mail.command("submission_status", #"{"submission":"\#(id)"}"#, as: token)
            #expect(one.text.contains("You have no such submission."))
            let (_, all) = try await mail.command("submission_status", as: token)
            #expect(all.text.contains(#""submissions":[]"#))
            // The same key of another agent is another command.
            let (other, _) = try await mail.command("submit_message", SubmittingTests.message, headers: ["Idempotency-Key: k"], as: token)
            #expect(other != id)
        }
    }

    /// The ledger can't be read at the start. Nothing is sent, not even when it can be read later: IDs would be others.
    @Test(arguments: ["missing", "damaged", "exposed"]) func withoutTheSecretNothingIsSent(how: String) async throws {
        let good = try #require(FileManager.default.contents(atPath: ledger))
        switch how {
        case "missing": try FileManager.default.removeItem(atPath: ledger)
        case "damaged": try Data(good.dropLast(9)).write(to: URL(fileURLWithPath: ledger))
        default: try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: ledger)
        }
        let bad = FileManager.default.contents(atPath: ledger)
        let world = SendingWorld()
        try await run(world) { mail in
            for key in ["k", nil] {
                #expect(try await submit(mail, key: key).text.contains("PhotonMail didn't accept this message, and it won't be sent."))
            }
            #expect(FileManager.default.contents(atPath: ledger) == bad)
            // Everything but sending works.
            #expect(try await mail.command("read_text", #"{"message":"7.5.INBOX"}"#).outcome.text.contains(#""outcome":"done""#))
            try good.write(to: URL(fileURLWithPath: ledger))
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: ledger)
            // Another key, because the outcome of the first is still kept.
            #expect(try await submit(mail, key: "l").state == nil)
            #expect(try mail.auditSteps().filter { $0.hasPrefix("submit") } == Array(repeating: "submit refused ledgerUnavailable", count: 3))
        }
        #expect(world.server.attempts == 0)
        let next = SendingWorld()
        try await run(next) { mail in try await wait(mail, for: "sent", of: try await submit(mail).id) }
        #expect(next.server.sent.count == 1)
    }

    /// The ledger remembers longer than the list of submissions, for example while the machine is off.
    @Test func theLedgerAnswersWhenTheListHasForgotten() async throws {
        let world = SendingWorld()
        try await run(world) { mail in
            let id = try await submit(mail).id
            try await wait(mail, for: "sent", of: id)
            mail.clock.advance(by: Submissions.lifetime)
            while try await mail.request("GET", "/mail/accounts/work/operations/\(id)").status != 404 { try await pause() }
            let again = try await submit(mail)
            #expect(again.id == id && again.state == "sent")
            mail.clock.advance(by: .seconds(16 * 60))
            while try await mail.request("GET", "/mail/accounts/work/operations/\(id)").status != 404 { try await pause() }
            #expect(try await submit(mail, SubmittingTests.message.replacing("Hello", with: "Bye")).text.contains("This key was used for another message."))
        }
        #expect(world.server.sent.count == 1)
    }

    @Test func nothingReadableIsStored() async throws {
        try await run { mail in
            let sent = try await submit(mail, key: "a-very-special-key")
            try await wait(mail, for: "sent", of: sent.id)
            let token = mail.authorization.split(separator: " ").last.map(String.init) ?? "?"
            let text = String(decoding: try #require(FileManager.default.contents(atPath: ledger)), as: UTF8.self)
            let request = try SubmissionRequest(
                to: [try OutgoingMailbox(address: "bob@example.com")], bcc: [try OutgoingMailbox(address: "carol@example.org")], subject: "Boat",
                text: "Hello\n.dot")
            #expect(text.contains(sent.id))
            // A plain hash of the message would let others check a guess.
            for part in ["special", "example", "Boat", "Hello", token, SHA256.hex(request.fingerprint)] { #expect(!text.contains(part), "\(part)") }
            let log = try mail.auditLines().description
            for part in ["special", token] { #expect(!log.contains(part)) }
        }
    }
}
