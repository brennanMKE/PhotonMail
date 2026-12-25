import Foundation
import HTTPCore
import MailCore
import OpenIDConnect
import Outbox
import Testing
@testable import PhotonMail

private let firstPage = "/mail/people"

extension Browser {
    /// The address of the page of the only message that waits.
    fileprivate func onlyMessage() async throws -> String {
        let page = try await get(firstPage)
        return try #require(page.link("/messages/"), "\(page.text)")
    }

    /// Reads the message and asks to approve it. Returns the address of the provider's page.
    fileprivate func ask(_ message: String) async throws -> String {
        let page = try await get(message)
        let left = try await post(try #require(page.link("/approve"), "\(page.text)"), page.fields)
        try #require(left.status == 200 && left.location == nil, "\(left.raw)")
        let address = try #require(left.link("/authorize?"))
        // The link and the automatic way are the same.
        #expect(left.text.contains("content=\"0;url=\(address.replacing("&", with: "&#38;"))\""))
        return address
    }

    /// The page with what came of it.
    fileprivate func settled(_ address: String) async throws -> Page {
        while true {
            let page = try await get(address)
            if !page.text.contains("being checked"), !page.text.contains("One moment") { return page }
            await Task.yield()
        }
    }

    /// Asks, signs in again and comes back.
    fileprivate func agree(to message: String, as subject: String) async throws -> Page {
        let back = try world.provider.signIn(subject, at: try await ask(message))
        let page = try await get(back)
        guard page.status == 200 else { return page }
        return try await settled(message)
    }
}

extension PeopleWorld {
    fileprivate func waitForSent(_ count: Int) async { while smtp.sent.count < count { await Task.yield() } }
    /// Waits until the agent hears that it ended.
    fileprivate func waitForState(_ id: String, _ expected: String) async throws { while try await state(id) != expected { await Task.yield() } }

    /// Nothing went out, and the message still waits.
    fileprivate func expectWaiting(_ id: String, _ place: SourceLocation = #_sourceLocation) async throws {
        #expect(try await state(id) == "waiting_for_approval" && smtp.sent.isEmpty, sourceLocation: place)
        #expect(try auditLines().allSatisfy { $0["action"] as? String != "approve" || $0["result"] as? String == "refused" }, sourceLocation: place)
    }

    /// The reason of the last refused approval, after as many as `count`.
    fileprivate func refusal(_ count: Int = 1, of action: String = "approve") async throws -> String? {
        let last = try await audit(action, count).last
        return last?["result"] as? String == "refused" ? last?["reason"] as? String : nil
    }

    fileprivate var approvals: String { folder + "/" + UsedSignIns.name }
}

@Suite(.timeLimit(.minutes(1))) struct ApprovingTests {
    // MARK: As it should be

    @Test func anApprovedMessageGoesOutOnce() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            let id = try await world.submit()
            let ann = try await world.browser(of: PeopleWorld.ann)
            let message = try await ann.onlyMessage()
            let page = try await ann.get(message)
            let digest = try #require(page.fields.first { $0.0 == "digest" }?.1)
            // The button comes after everything that is approved with it.
            let text = page.text
            let button = try #require(text.range(of: "Sign in to approve")).lowerBound
            for part in ["bob@example.com", "carol@example.org", "Boat &lt;b&gt;", "&lt;script&gt;", "End of the message"] {
                #expect(try #require(text.range(of: part)).lowerBound < button, "\(part)")
            }

            let address = try await ann.ask(message)
            #expect(address.contains("prompt=login") && address.contains("max_age=0") && !address.contains(digest))
            try await world.expectWaiting(id)
            world.time.advance(30)
            // Back at the message, without the provider's code in the address.
            let back = try await ann.send("GET", try world.provider.signIn(PeopleWorld.ann, at: address))
            #expect(back.status == 303 && back.location == message)

            await world.waitForSent(1)
            try await world.waitForState(id, "sent")
            #expect(world.smtp.sent.map(\.recipients) == [["bob@example.com", "carol@example.org"]])
            let after = try await ann.settled(message)
            #expect(after.status == 200 && after.text.contains("You approved this message"))
            #expect(try await ann.get(firstPage).text.contains("Sent"))
            // Nobody else learns of it.
            #expect(try await world.browser(of: PeopleWorld.bo).get(message).status == 404)

            let record = try #require(try await world.audit("approve", 1).first)
            #expect(record["result"] as? String == "allowed" && record["digest"] as? String == digest && record["person"] as? String == "Ann")
            #expect(record["subject"] as? String == PeopleWorld.ann && record["agent"] as? String == "helper" && record["account"] as? String == "work")
            let sent = try await world.audit("send", 2)
            #expect(sent.allSatisfy { $0["digest"] as? String == digest })
            let log = String(decoding: try #require(FileManager.default.contents(atPath: world.folder + "/audit.jsonl")), as: UTF8.self)
            #expect(!log.contains("Boat") && !log.contains("alert") && !log.contains("code-"))
        }
    }

    @Test func turningDownNeedsOnlyASession() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            let id = try await world.submit()
            let ann = try await world.browser(of: PeopleWorld.ann)
            let message = try await ann.onlyMessage()
            #expect(try await ann.post(message + "/reject").location == message)
            #expect(try await ann.settled(message).text.contains("You turned this message down"))
            #expect(try await world.state(id) == "not_sent" && world.smtp.sent.isEmpty)
            let record = try #require(try await world.audit("reject", 1).first)
            #expect(record["result"] as? String == "done" && record["person"] as? String == "Ann" && record["digest"] is String)
        }
    }

    // MARK: Every wrong way

    /// Without the provider there is no way, whatever a session or a token does.
    @Test func nothingButASignInApproves() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            let id = try await world.submit()
            let ann = try await world.browser(of: PeopleWorld.ann)
            let message = try await ann.onlyMessage()
            let fields = try await ann.get(message).fields
            // Asking is not approving, also not many times.
            for _ in 0..<3 { _ = try await ann.ask(message) }
            #expect(try await ann.get(message + "/approve").status == 405)
            // Coming back without having been at the provider, or with an answer that nobody gave.
            for query in ["", "?code=x", "?code=x&state=y"] {
                #expect(try await ann.copy().get(firstPage + "/sign-in/home/callback" + query).status == 400, "\(query)")
            }
            // An agent, with its token alone or with a stolen session too.
            let body = Form.encode(fields)
            for path in [message + "/approve", message + "/reject", firstPage + "/continue"] {
                #expect(try await world.agent("helper", "POST", path, body: body).status == 403)
                #expect(try await ann.send("POST", path, ["Authorization: Bearer \(world.tokens["helper"]!.reveal())", "Origin: \(PeopleWorld.origin)"], body: body)
                    .status == 403)
            }
            for name in ["approve", "approve_message", "resume_sending", "continue"] {
                #expect(try await world.agent("helper", "POST", "/mail/accounts/work/commands/\(name)", body: "{}").status == 404)
            }
            // Time alone does nothing either.
            world.time.advance(3600)
            try await world.expectWaiting(id)
        }
    }

    @Test func nobodyApprovesForSomebodyElse() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            let forAnn = try await world.submit(), forBo = try await world.submit(by: "mate", in: "boat")
            // Ann owns the server, and that gives her nothing here.
            let ann = try await world.browser(of: PeopleWorld.ann), bo = try await world.browser(of: PeopleWorld.bo)
            let (annsMessage, bosMessage) = (try await ann.onlyMessage(), try await bo.onlyMessage())
            for (browser, message) in [(ann, bosMessage), (bo, annsMessage)] {
                let fields = try await (message == annsMessage ? ann : bo).get(message).fields
                for action in ["/approve", "/reject"] { #expect(try await browser.post(message + action, fields).status == 404) }
            }
            // Bo signs in where Ann was asked to, in the same browser.
            let address = try await ann.ask(annsMessage)
            #expect(try await ann.copy().get(try world.provider.signIn(PeopleWorld.bo, at: address)).status == 403)
            // Bo takes Ann's question into another browser, also with the cookie of the question.
            let mixed = bo.copy()
            #expect(try await mixed.get(try world.provider.signIn(PeopleWorld.ann, at: address)).status == 400)
            for (name, value) in ann.cookies where mixed.cookies[name] == nil { mixed.cookies[name] = value }
            #expect(try await mixed.get(try world.provider.signIn(PeopleWorld.ann, at: address)).status == 403)
            try await world.expectWaiting(forAnn)
            #expect(try await world.state(forBo, by: "mate", in: "boat") == "waiting_for_approval")
        }
    }

    /// One second before the question is too old, although PhotonHTTP allows for clocks that differ.
    @Test func aSignInFromBeforeProvesNothing() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            let id = try await world.submit()
            let ann = try await world.browser(of: PeopleWorld.ann)
            let message = try await ann.onlyMessage()
            world.provider.change { [now = world.time.now] in $0.claims["auth_time"] = "\(now - 1)" }
            #expect(try await ann.agree(to: message, as: PeopleWorld.ann).text.contains("ask you to sign in again"))
            #expect(try await world.refusal() == "signInTooOld")
            world.provider.change { [now = world.time.now] in $0.claims["auth_time"] = "\(now - 3600)" }
            #expect(try await ann.agree(to: message, as: PeopleWorld.ann).status == 502)
            try await world.expectWaiting(id)
        }
    }

    @Test func aProviderThatDoesNotSayWhenCanNotBeUsed() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            world.provider.change { $0.claims["auth_time"] = .some(nil) }
            let id = try await world.submit()
            // Signing in and looking work.
            let ann = try await world.browser(of: PeopleWorld.ann)
            let message = try await ann.onlyMessage()
            let page = try await ann.agree(to: message, as: PeopleWorld.ann)
            #expect(page.status >= 400, "\(page.text)")
            try await world.expectWaiting(id)
        }
    }

    /// The same way back twice, at a provider that would let it pass.
    @Test func anApprovalWorksOnce() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            world.provider.change { $0.codesStay = true }
            world.smtp.set(.fails)
            try await world.submit()
            let ann = try await world.browser(of: PeopleWorld.ann)
            let message = try await ann.onlyMessage()
            let back = try world.provider.signIn(PeopleWorld.ann, at: try await ann.ask(message))
            let copy = ann.copy()
            #expect(try await ann.get(back).status == 200)
            _ = try await world.audit("approve", 1)
            #expect(try await copy.get(back).status == 200)
            #expect(try await world.refusal(2) == "notApproved")
            #expect(try await world.audit("approve", 2).filter { $0["result"] as? String == "allowed" }.count == 1)
        }
    }

    /// One sign-in at the provider is good for one message, even if two were asked for at once.
    @Test func oneSignInApprovesOneMessage() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            try await world.submit()
            let second = try await world.submit(#"{"to":["dora@example.net"],"subject":"Second","text":"Two"}"#)
            let ann = try await world.browser(of: PeopleWorld.ann)
            let links = try await ann.get(firstPage).text.matches(of: /href="([^"]*\/messages\/[^"]*)">(.*?)<\/a>/).map { (String($0.1), String($0.2)) }
            let one = try #require(links.first { $0.1.contains("Boat") }).0, two = try #require(links.first { $0.1.contains("Second") }).0
            _ = try await ann.agree(to: one, as: PeopleWorld.ann)
            await world.waitForSent(1)
            #expect(try await ann.agree(to: two, as: PeopleWorld.ann).text.contains("was used before"))
            #expect(try await world.refusal(2) == "signInUsed")
            #expect(try await world.state(second) == "waiting_for_approval" && world.smtp.sent.count == 1)
            // A new one counts.
            world.time.advance(1)
            _ = try await ann.agree(to: two, as: PeopleWorld.ann)
            await world.waitForSent(2)
        }
    }

    @Test func afterARestartNothingFromBeforeCounts() async throws {
        let folder = try ReadingServer.makeFolder(), time = PeopleWorld.TestTime()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try await ReadingServer.makeLedger(in: folder)
        let provider = try FakeProvider { time.now }
        var cookies: [String: String] = [:], back = ""
        try await PeopleWorld.run(in: folder, time: time, provider: provider) { (world: PeopleWorld) async throws in
            try await world.submit()
            let ann = try await world.browser(of: PeopleWorld.ann)
            _ = try await ann.agree(to: try await ann.onlyMessage(), as: PeopleWorld.ann)
            await world.waitForSent(1)
            // Another one is left at the provider.
            time.advance(1)
            try await world.submit(#"{"to":["dora@example.net"],"subject":"Left","text":"Two"}"#)
            back = try provider.signIn(PeopleWorld.ann, at: try await ann.ask(try await ann.onlyMessage()))
            cookies = ann.cookies
        }
        time.advance(-1)
        try await PeopleWorld.run(in: folder, time: time, provider: provider) { (world: PeopleWorld) async throws in
            let id = try await world.submit(#"{"to":["dora@example.net"],"subject":"Left","text":"Two"}"#)
            let ann = world.browser()
            ann.cookies = cookies
            // The same words, but another message. The session still counts, and the sign-in names what is gone.
            let left = try await ann.get(back)
            #expect(left.status == 200)
            #expect(try await world.audit("approve", 2).last?["reason"] as? String == "notFound")
            // A sign-in as old as the one that was used before the restart.
            #expect(try await ann.agree(to: try await ann.onlyMessage(), as: PeopleWorld.ann).text.contains("was used before"))
            #expect(try await world.audit("approve", 3).last?["reason"] as? String == "signInUsed")
            #expect(try await world.state(id) == "waiting_for_approval" && world.smtp.sent.isEmpty)
        }
    }

    /// The message that they saw, or none.
    @Test func anotherMessageIsNotApproved() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            let id = try await world.submit()
            let ann = try await world.browser(of: PeopleWorld.ann)
            let message = try await ann.onlyMessage()
            let digest = try #require(try await ann.get(message).fields.first).1
            for fields in [[], [("digest", "")], [("digest", String(repeating: "0", count: 64))], [("digest", digest.uppercased() + "x")],
                           [("digest", digest), ("digest", digest)], [("other", digest)]] {
                #expect(try await ann.post(message + "/approve", fields).status == 409, "\(fields)")
            }
            // The agent takes it back while Ann is at the provider, and hands in another one.
            let back = try world.provider.signIn(PeopleWorld.ann, at: try await ann.ask(message))
            #expect(try await world.agent(
                "helper", "POST", "/mail/accounts/work/commands/cancel_submission", body: #"{"submission":"\#(id)"}"#).status == 202)
            try await world.waitForState(id, "cancelled")
            let other = try await world.submit(#"{"to":["eve@example.net"],"subject":"Boat <b>","text":"Other"}"#)
            _ = try await ann.get(back)
            #expect(try await ann.settled(message).text.contains("Nothing was approved"))
            #expect(try await world.refusal() == "notFound")
            try await world.expectWaiting(other)
        }
    }

    /// Another site can't press the buttons.
    @Test func forgedRequestsAreRefused() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            let id = try await world.submit()
            let ann = try await world.browser(of: PeopleWorld.ann)
            let message = try await ann.onlyMessage()
            let fields = try await ann.get(message).fields
            for path in [message + "/approve", message + "/reject", firstPage + "/continue"] {
                for origin in ["https://evil.example", "https://mail.example.com", "null"] {
                    #expect(try await ann.copy().post(path, fields, origin: origin).status == 403, "\(path) \(origin)")
                }
                let page = try await ann.copy().send(
                    "POST", path, ["Sec-Fetch-Site: cross-site", "Content-Type: application/x-www-form-urlencoded"], body: Form.encode(fields))
                #expect(page.status == 403)
                #expect(try await world.browser().post(path, fields).status != 200)
            }
            // Nor can it send Ann back with a sign-in that another browser began.
            let back = try world.provider.signIn(PeopleWorld.ann, at: try await ann.ask(message))
            let other = try await world.browser(of: PeopleWorld.ann)
            #expect(try await other.get(back).status == 400)
            try await world.expectWaiting(id)
        }
    }

    /// The role may change while somebody is at the provider.
    @Test func somebodyWhoIsShutOutMeanwhileApprovesNothing() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            try await world.submit(by: "mate", in: "boat")
            let bo = try await world.browser(of: PeopleWorld.bo)
            let back = try world.provider.signIn(PeopleWorld.bo, at: try await bo.ask(try await bo.onlyMessage()))
            let entry = #""Bo": {"issuer": "https://id.example.com", "subject": "bo-2""#
            _ = try world.mail.apply(world.configuration { $0.replacing(entry, with: entry + #", "revoked": true"#) })
            #expect(try await bo.send("GET", back).status == 403)
            _ = try await world.audit("drop", 1)
            #expect(world.smtp.sent.isEmpty)
            #expect(try world.auditLines().allSatisfy { $0["action"] as? String != "approve" })
        }
    }

    /// "Turned down" would be a promise that nobody can keep.
    @Test func aMessageOnItsWayIsNotSimplyTurnedDown() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            let id = try await world.submit()
            let ann = try await world.browser(of: PeopleWorld.ann)
            let message = try await ann.onlyMessage()
            // The server has all of it, and hasn't answered yet.
            world.smtp.set(.holdsAnswer)
            _ = try await ann.get(try world.provider.signIn(PeopleWorld.ann, at: try await ann.ask(message)))
            await world.smtp.waitUntilHolding()
            _ = try await ann.settled(message)
            for _ in 0..<5 {
                #expect(try await ann.post(message + "/reject").location == message)
                let page = try await ann.settled(message)
                #expect(page.text.contains("on its way already") && !page.text.contains("You turned this message down"), "\(page.text)")
            }
            world.smtp.release()
            try await world.waitForState(id, "sent")
            #expect(try await ann.settled(message).text.contains("on its way already"))
            #expect(try await ann.get(firstPage).text.contains("Sent"))
            #expect(try world.auditLines().filter { $0["action"] as? String == "reject" }.count == 1)
        }
    }

    // MARK: The file of used sign-ins

    /// Nothing is approved that can't be written down first.
    @Test func withoutTheFileNothingIsApproved() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            let id = try await world.submit()
            let ann = try await world.browser(of: PeopleWorld.ann)
            let message = try await ann.onlyMessage()
            try Data("{}".utf8).write(to: URL(filePath: world.approvals))
            for (index, mode) in [0o600, 0o644].enumerated() {
                try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: world.approvals)
                #expect(try await ann.agree(to: message, as: PeopleWorld.ann).text.contains("couldn't write down that you signed in"))
                #expect(try await world.refusal(index + 1) == "signInNotRecorded")
            }
            #expect(world.reports.all.contains { $0.contains("\"approvals\" in the dataFolder: it is damaged") && !$0.contains("password") })
            try await world.expectWaiting(id)
            #expect(try Data(contentsOf: URL(filePath: world.approvals)) == Data("{}".utf8))

            try FileManager.default.removeItem(atPath: world.approvals)
            _ = try await ann.agree(to: message, as: PeopleWorld.ann)
            await world.waitForSent(1)
            #expect(try FileManager.default.attributesOfItem(atPath: world.approvals)[.posixPermissions] as? Int == 0o600)
        }
    }

    /// A crash between writing it down and approving: the sign-in is used, and a new one is needed. At every step of the disk.
    @Test func aUsedSignInStaysUsedAfterACrash() async throws {
        let folder = try ReadingServer.makeFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let ann = PersonID(issuer: "https://id.example.com", subject: "ann-1"), bo = PersonID(issuer: "https://id.example.com", subject: "bo-2")
        let file = { UsedSignIns(dataFolder: folder) }
        try await file().use("a", of: ann, signedInAt: 100, at: 100)
        // The same, one that is no newer, and one that is older.
        for (id, time) in [("a", 200), ("b", 100), ("c", 99)] as [(String, Int64)] {
            await #expect(throws: UsedSignIns.Problem.used) { try await file().use(id, of: ann, signedInAt: time, at: 100) }
        }
        try await file().use("d", of: bo, signedInAt: 100, at: 100)
        try await file().use("e", of: ann, signedInAt: 101, at: 101)

        // Whatever fails, it never says that it worked. Afterwards the sign-in is used or it isn't, and never twice.
        var steps = 0
        while true {
            // It is written in pieces, so it has to stay as long as it is.
            try FileManager.default.removeItem(atPath: folder + "/" + UsedSignIns.name)
            try await file().use("a", of: ann, signedInAt: 100, at: 100)
            let calls = FakeRoot()
            calls.fail(after: steps)
            let (id, time) = ("f\(steps)", Int64(200 + steps))
            do throws(UsedSignIns.Problem) {
                try await UsedSignIns(dataFolder: folder, calls: calls).use(id, of: ann, signedInAt: time, at: time)
                break
            } catch { guard case .file = error else { return #expect(Bool(false), "\(error)") } }
            _ = try? await file().use(id, of: ann, signedInAt: time, at: time)
            await #expect(throws: UsedSignIns.Problem.used) { try await file().use(id, of: ann, signedInAt: time, at: time) }
            steps += 1
            try #require(steps < 20)
        }
        #expect(steps >= 3)
    }

    @Test func theFileStaysSmall() async throws {
        let folder = try ReadingServer.makeFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let file = UsedSignIns(dataFolder: folder), ann = PersonID(issuer: "https://id.example.com", subject: "ann-1")
        let entries = (0..<UsedSignIns.limit).map { #"{"id":"\#($0)","issuer":"i","subject":"\#($0)","signedInAt":100,"usedAt":100}"# }
        let path = folder + "/" + UsedSignIns.name
        #expect(FileManager.default.createFile(
            atPath: path, contents: Data(#"{"version":1,"used":[\#(entries.joined(separator: ","))]}"#.utf8), attributes: [.posixPermissions: 0o600]))
        await #expect(throws: UsedSignIns.Problem.tooMany) { try await file.use("x", of: ann, signedInAt: 200, at: 200) }
        // A day later the old ones are gone.
        let later = 101 + UsedSignIns.lifetime
        try await file.use("x", of: ann, signedInAt: later, at: later)
        #expect(try Data(contentsOf: URL(filePath: path)).count < 300)
    }

    // MARK: Turning sending on again

    @Test func onlyTheOwnerTurnsSendingOnAgain() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            let ledger = try #require(world.mail.background?.ledger)
            let ann = try await world.browser(of: PeopleWorld.ann), bo = try await world.browser(of: PeopleWorld.bo)
            #expect(try await ann.settled(firstPage).text.contains("Mail can be sent"))
            #expect(try await ann.post(firstPage + "/continue", [("mark", "0")]).status == 409)
            try await ledger.stop()
            world.time.advance(10)

            let page = try await ann.settled(firstPage)
            #expect(page.text.contains("Nothing is sent") && page.text.contains("Sign in to send again"))
            let fields = page.fields
            #expect(fields.map(\.0) == ["mark"])
            // Bo sees nothing of it and can't do it.
            #expect(try await !bo.get(firstPage).text.contains("<h2>Sending"))
            #expect(try await bo.post(firstPage + "/continue", fields).status == 404)
            #expect(try await ann.post(firstPage + "/continue", [("mark", "abc")]).status == 409)

            func ask() async throws -> String { try #require(try await ann.post(firstPage + "/continue", fields).link("/authorize?")) }
            // A sign-in from before, and one by Bo.
            world.provider.change { [now = world.time.now] in $0.claims["auth_time"] = "\(now - 1)" }
            _ = try await ann.get(try world.provider.signIn(PeopleWorld.ann, at: try await ask()))
            #expect(try await world.refusal(of: "continueSending") == "signInTooOld")
            world.provider.change { $0.claims["auth_time"] = nil }
            let asked = try await ask()
            #expect(try await ann.copy().get(try world.provider.signIn(PeopleWorld.bo, at: asked)).status == 403)
            #expect(try await ledger.status().stop == .owner)

            // Two questions about the same stop: the second answer comes after another stop, which it isn't for.
            let first = try await ask(), browser = ann.copy()
            let second = try await ask()
            #expect(try await browser.get(try world.provider.signIn(PeopleWorld.ann, at: first)).status == 200)
            while try await ledger.status().stop != nil { await Task.yield() }
            let record = try #require(try await world.audit("continueSending", 2).last)
            #expect(record["result"] as? String == "allowed" && record["person"] as? String == "Ann" && record["agent"] is NSNull)
            #expect(try await ann.settled(firstPage).text.contains("Mail can be sent"))
            try await ledger.stop()
            world.time.advance(10)
            _ = try await ann.get(try world.provider.signIn(PeopleWorld.ann, at: second))
            #expect(try await world.refusal(3, of: "continueSending") == "notStopped")
            #expect(try await ledger.status().stop == .owner)
        }
    }

    /// An approval doesn't go around the stop.
    @Test func anApprovedMessageIsHeldWhileSendingIsStopped() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            let id = try await world.submit()
            let ann = try await world.browser(of: PeopleWorld.ann)
            let message = try await ann.onlyMessage()
            try await #require(world.mail.background?.ledger).stop()
            _ = try await ann.agree(to: message, as: PeopleWorld.ann)
            try await world.waitForState(id, "not_sent")
            #expect(world.smtp.sent.isEmpty)
        }
    }
}
