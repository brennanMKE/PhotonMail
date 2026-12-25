import MailTestSupport
import Foundation
import HTTP1
import HTTPCore
import HTTPServer
import HTTPTestSupport
import MailCore
import OpenIDConnect
@testable import Outbox
import Testing
@testable import PhotonMail

private let firstPage = "/mail/people"
private let evilMessage = #"{"to":["eve@example.net"],"subject":"Evil","text":"Two"}"#

/// Only the pages for people.
private struct OnlyPeople: HTTPHandler {
    let site: PeopleSite
    func handle(_ request: HTTPRequest, context: RequestContext) async throws -> HTTPResponse { try await site.answer(request, context: context) }
}

extension Browser {
    /// The address of the page of the only message that waits.
    fileprivate func onlyMessage() async throws -> String {
        let page = try await get(firstPage)
        return try #require(page.link("/messages/"), "\(page.text)")
    }

    /// The address of the page of a message that waits, by a part of its subject.
    fileprivate func message(_ subject: String) async throws -> String {
        let links = try await get(firstPage).text.matches(of: /href="([^"]*\/messages\/[^"]*)">(.*?)<\/a>/).map { (String($0.1), String($0.2)) }
        return try #require(links.first { $0.1.contains(subject) }).0
    }

    /// Reads the message and presses the button. A second passes first, because a sign-in counts only if it is later than the one of the session.
    fileprivate func press(_ message: String) async throws -> Page {
        world.time.advance(1)
        let page = try await get(message)
        return try await post(try #require(page.link("/approve"), "\(page.text)"), page.fields)
    }

    /// Reads the message and asks to approve it. Returns the address of the provider's page.
    fileprivate func ask(_ message: String) async throws -> String {
        let left = try await press(message)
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
            try await pause()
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
    fileprivate func waitForSent(_ count: Int) async throws { while smtp.sent.count < count { try await pause() } }
    /// Waits until the agent hears that it ended.
    fileprivate func waitForState(_ id: String, _ expected: String) async throws { while try await state(id) != expected { try await pause() } }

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

            try await world.waitForSent(1)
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
            var address = try await ann.ask(annsMessage)
            #expect(try await ann.copy().get(try world.provider.signIn(PeopleWorld.bo, at: address)).status == 403)
            address = try await ann.ask(annsMessage)
            // Bo takes Ann's question into another browser, also with the cookie of the question.
            let mixed = bo.copy()
            #expect(try await mixed.get(try world.provider.signIn(PeopleWorld.ann, at: address)).status == 400)
            address = try await ann.ask(annsMessage)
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
            #expect(try await copy.get(back).status == 400)
            // Nor with another code for the same question.
            #expect(try await copy.get(back.replacing("code=", with: "code=x")).status == 400)
            #expect(try world.auditLines().filter { $0["action"] as? String == "approve" }.count == 1)
        }
    }

    /// One sign-in at the provider is good for one message, even if the provider names it again for the next.
    @Test func oneSignInApprovesOneMessage() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            try await world.submit()
            let second = try await world.submit(#"{"to":["dora@example.net"],"subject":"Second","text":"Two"}"#)
            let ann = try await world.browser(of: PeopleWorld.ann)
            let one = try await ann.message("Boat"), two = try await ann.message("Second")
            world.provider.change { [now = world.time.now] in $0.claims["auth_time"] = "\(now + 2)" }
            _ = try await ann.agree(to: one, as: PeopleWorld.ann)
            try await world.waitForSent(1)
            #expect(try await ann.agree(to: two, as: PeopleWorld.ann).text.contains("was used before"))
            #expect(try await world.refusal(2) == "signInUsed")
            #expect(try await world.state(second) == "waiting_for_approval" && world.smtp.sent.count == 1)
            // A new one counts.
            world.provider.change { $0.claims["auth_time"] = nil }
            _ = try await ann.agree(to: two, as: PeopleWorld.ann)
            try await world.waitForSent(2)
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
            try await world.waitForSent(1)
            // Another one is left at the provider.
            time.advance(1)
            try await world.submit(#"{"to":["dora@example.net"],"subject":"Left","text":"Two"}"#)
            back = try provider.signIn(PeopleWorld.ann, at: try await ann.ask(try await ann.onlyMessage()))
            cookies = ann.cookies
        }
        // So that the next question comes in the same second as the one that was approved.
        time.advance(-3)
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

    // MARK: With a copied session

    /// Ann signs in for her own question, but the page of the provider is that of somebody else's question, for another message. Her browser
    /// gets the code, and it fails there. It must not work anywhere else afterwards.
    @Test(arguments: ["code=", "c%6Fde=", "x=1&code="]) func aCodeThatArrivedNeverCountsAgain(spelling: String) async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            let ids = [try await world.submit(), try await world.submit(evilMessage)]
            let ann = try await world.browser(of: PeopleWorld.ann)
            let good = try await ann.message("Boat"), evil = try await ann.message("Evil")
            let agent = ann.copy()
            // So long ago that it isn't open any more. Otherwise the other question would be refused.
            _ = try await ann.ask(good)
            world.time.advance(PeopleDirectory.questionLifetime)
            let address = try await agent.ask(evil)
            let back = try world.provider.signIn(PeopleWorld.ann, at: address)
            #expect(try await ann.get(back).status == 400)
            #expect(try await agent.get(back.replacing("code=", with: spelling)).status == 400)

            // The same if the state was changed, so that only the code is known, or so that the whole query is no good.
            for state in ["other", "%FF", "x&state=y"] {
                let address = try await agent.ask(evil)
                let back = try world.provider.signIn(PeopleWorld.ann, at: address)
                #expect(try await ann.get(back.replacing(/state=[^&]*/, with: "state=" + state)).status == 400)
                #expect(try await agent.get(back).status == 400, "\(state)")
            }
            for id in ids { #expect(try await world.state(id) == "waiting_for_approval") }
            #expect(world.smtp.sent.isEmpty)
            // Ann can still approve what she wants, once the other question is over.
            world.time.advance(PeopleDirectory.questionLifetime)
            _ = try await ann.agree(to: good, as: PeopleWorld.ann)
            try await world.waitForSent(1)
            #expect(world.smtp.sent[0].recipients.contains("bob@example.com"))
        }
    }

    // MARK: One open question

    /// The agent asks first, and Ann signs in on its page. Its code never reaches PhotonMail before the agent brings it, as with another
    /// `response_mode`.
    @Test func aSwapFailsIfTheAgentAskedFirst() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            let id = try await world.submit(), other = try await world.submit(evilMessage)
            let ann = try await world.browser(of: PeopleWorld.ann)
            let good = try await ann.message("Boat"), evil = try await ann.message("Evil")
            let agent = ann.copy()
            let address = try await agent.ask(evil)
            let page = try await ann.press(good)
            #expect(page.status == 409 && page.link("/authorize?") == nil && page.location == nil)
            #expect(page.text.contains("nothing was approved") && page.link("/sign-out") != nil && page.link("/messages/") == good)
            #expect(world.reports.all.contains { $0.contains("\"Ann\" asked to approve two things at once") })

            #expect(try await agent.get(try world.provider.signIn(PeopleWorld.ann, at: address)).status == 200)
            #expect(try await world.refusal() == "signInCancelled")
            #expect(try await agent.settled(evil).text.contains("This sign-in was cancelled"))
            for id in [id, other] { try await world.expectWaiting(id) }

            // The next question works after the pause.
            #expect(try await ann.press(good).status == 409)
            world.time.advance(PeopleDirectory.questionLifetime)
            _ = try await ann.agree(to: good, as: PeopleWorld.ann)
            try await world.waitForState(id, "sent")
            #expect(try await world.state(other) == "waiting_for_approval" && world.smtp.sent.count == 1)
        }
    }

    @Test func aSwapFailsIfThePersonAskedFirst() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            let id = try await world.submit(), other = try await world.submit(evilMessage)
            let ann = try await world.browser(of: PeopleWorld.ann)
            let good = try await ann.message("Boat"), evil = try await ann.message("Evil")
            let agent = ann.copy()
            let address = try await ann.ask(good)
            // The agent gets no page of the provider that it could show to Ann.
            let page = try await agent.press(evil)
            #expect(page.status == 409 && page.link("/authorize?") == nil && page.location == nil)
            // Ann's own question is cancelled too.
            #expect(try await ann.get(try world.provider.signIn(PeopleWorld.ann, at: address)).status == 200)
            #expect(try await ann.settled(good).text.contains("This sign-in was cancelled"))
            #expect(try await world.refusal() == "signInCancelled")
            for id in [id, other] { try await world.expectWaiting(id) }

            world.time.advance(PeopleDirectory.questionLifetime)
            _ = try await ann.agree(to: good, as: PeopleWorld.ann)
            try await world.waitForState(id, "sent")
            #expect(try await world.state(other) == "waiting_for_approval" && world.smtp.sent.count == 1)
        }
    }

    /// The agent cancels Ann's question, and asks again while she is at the provider. She would sign in on the page that it shows her.
    @Test func aSwapFailsIfTheAgentAsksTwice() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            let ids = [try await world.submit(), try await world.submit(evilMessage)]
            let ann = try await world.browser(of: PeopleWorld.ann)
            let good = try await ann.message("Boat"), evil = try await ann.message("Evil")
            let agent = ann.copy()
            let address = try await ann.ask(good)
            #expect(try await agent.press(evil).status == 409)
            let page = try await agent.press(evil)
            #expect(page.status == 409 && page.location == nil)
            if let stolen = page.link("/authorize?") {
                // It must not come to this. If it does, this is how the agent goes on.
                _ = try await agent.get(try world.provider.signIn(PeopleWorld.ann, at: stolen))
                _ = try await agent.settled(evil)
            } else {
                // Ann's own page is no good to anybody either.
                _ = try await ann.get(try world.provider.signIn(PeopleWorld.ann, at: address))
                #expect(try await world.refusal() == "signInCancelled")
            }
            for id in ids { try await world.expectWaiting(id) }
        }
    }

    @Test func thePauseEndsByItself() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            let id = try await world.submit(), other = try await world.submit(evilMessage)
            let ann = try await world.browser(of: PeopleWorld.ann)
            let good = try await ann.message("Boat"), evil = try await ann.message("Evil")
            _ = try await ann.ask(good)
            let page = try await ann.press(evil)
            #expect(page.status == 409 && page.text.contains("Minutes until you can approve something again: 10."))
            // Whatever is pressed, also in the last second, and it takes no longer because of that. Each press takes a second.
            world.time.advance(300)
            #expect(try await ann.press(good).status == 409)
            world.time.advance(PeopleDirectory.questionLifetime - 303)
            let last = try await ann.press(evil)
            #expect(last.status == 409 && last.text.contains("something again: 1."))
            // Turning down works all the time.
            #expect(try await ann.post(evil + "/reject").location == evil)
            try await world.waitForState(other, "not_sent")
            _ = try await ann.agree(to: good, as: PeopleWorld.ann)
            try await world.waitForState(id, "sent")
            #expect(world.reports.all.filter { $0.contains("two things at once") }.count == 1)
        }
    }

    /// Somebody closed the provider's page and presses the button again.
    @Test func theSameQuestionAgainReplacesTheFirst() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            let id = try await world.submit()
            let ann = try await world.browser(of: PeopleWorld.ann)
            let message = try await ann.onlyMessage()
            let first = try await ann.ask(message), old = ann.copy()
            let second = try await ann.ask(message)
            _ = try await old.get(try world.provider.signIn(PeopleWorld.ann, at: first))
            #expect(try await world.refusal() == "signInCancelled")
            #expect(try await ann.settled(message).status == 200)
            try await world.expectWaiting(id)
            // The old one didn't close the new one.
            _ = try await ann.get(try world.provider.signIn(PeopleWorld.ann, at: second))
            try await world.waitForSent(1)
            #expect(!world.reports.all.contains { $0.contains("two things at once") })
        }
    }

    @Test func aQuestionEndsAfterTenMinutes() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            try await world.submit()
            let other = try await world.submit(evilMessage)
            let ann = try await world.browser(of: PeopleWorld.ann)
            let one = try await ann.message("Boat"), two = try await ann.message("Evil")
            let address = try await ann.ask(one), old = ann.copy()
            world.time.advance(PeopleDirectory.questionLifetime)
            #expect(try await old.get(try world.provider.signIn(PeopleWorld.ann, at: address)).status == 400)
            #expect(world.smtp.sent.isEmpty)
            // It isn't in the way of the next.
            _ = try await ann.agree(to: two, as: PeopleWorld.ann)
            try await world.waitForState(other, "sent")
        }
    }

    @Test func questionsOfTwoPeopleAreApart() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            try await world.submit()
            try await world.submit(by: "mate", in: "boat")
            let ann = try await world.browser(of: PeopleWorld.ann), bo = try await world.browser(of: PeopleWorld.bo)
            let first = try await ann.ask(try await ann.onlyMessage()), second = try await bo.ask(try await bo.onlyMessage())
            _ = try await ann.get(try world.provider.signIn(PeopleWorld.ann, at: first))
            _ = try await bo.get(try world.provider.signIn(PeopleWorld.bo, at: second))
            try await world.waitForSent(2)
        }
    }

    /// The sign-in is back and waits in the queue. Then somebody asks for something else.
    @Test func aQuestionCanBeCancelledWhileItsAnswerWaits() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            let ids = [try await world.submit(), try await world.submit(evilMessage)]
            let ann = try await world.browser(of: PeopleWorld.ann)
            let one = try await ann.message("Boat"), two = try await ann.message("Evil")
            // The same people and messages, but the task that decides doesn't run yet.
            let background = try #require(world.mail.background), people = try #require(background.people)
            let decisions = OwnerDecisions(
                directory: people.directory, outbox: try #require(people.outbox), ledger: try #require(background.ledger), log: background.log,
                used: UsedSignIns(dataFolder: world.folder), now: people.now, report: { _ in })
            let configuration = try world.configuration(), file = SignInFile(dataFolder: world.folder)
            let setup = PeopleSetup(
                configuration: configuration, signIn: try #require(configuration.signIn), secrets: try await file.prepare(), file: file,
                transport: world.provider, report: { _ in })
            var access = AccessRules()
            access.hostNames = ["mail.example.com"]
            let site = try PeopleSite(
                setup, below: "/mail", access: access,
                people: PeopleAccess(directory: people.directory, desk: people.desk, outbox: people.outbox, decisions: decisions, now: people.now),
                submissions: nil)
            let listener = InMemoryListener()
            let server = Server(listeners: [listener], protocols: [HTTP1.withoutTimeouts], handler: OnlyPeople(site: site))
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await server.run() }
                defer { group.cancelAll() }
                _ = try await server.waitUntilRunning()
                ann.listener = listener
                let back = try world.provider.signIn(PeopleWorld.ann, at: try await ann.ask(one))
                #expect(try await ann.send("GET", back).status == 303)
                let person = PersonID(issuer: world.provider.issuer, subject: PeopleWorld.ann), message = String(one.split(separator: "/").last!)
                #expect(decisions.answer(for: message, to: person) == .beingChecked)
                #expect(try await ann.press(two).status == 409)
                decisions.stop()
                await decisions.run()
                #expect(decisions.answer(for: message, to: person) == .refused(.cancelled))
                server.requestShutdown()
                try await group.waitForAll()
            }
            #expect(try await world.refusal() == "signInCancelled")
            for id in ids { try await world.expectWaiting(id) }
        }
    }

    @Test func theDirectoryKeepsOneQuestionForEach() throws {
        let configuration = try #require(checkPeople().configuration), directory = PeopleDirectory(configuration)
        let ann = PersonID(issuer: "https://id.example.com", subject: "ann-1"), bo = PersonID(issuer: "https://id.example.com", subject: "bo-2")
        let one = OwnerAction.approve(message: "1", digest: .zero), changed = OwnerAction.approve(message: "1", digest: .one)
        let two = OwnerAction.continueSending(mark: "1")
        let end = PeopleDirectory.questionLifetime
        func ask(_ action: OwnerAction, at time: Int64) throws -> String {
            guard case .open(let mark) = directory.ask(for: action, by: ann, at: time) else { throw CancellationError() }
            return mark
        }
        // Once, for exactly this person and action, and also with another digest or stop mark it is something else.
        var mark = try ask(one, at: 0)
        #expect(!directory.close(mark, for: one, by: bo, at: 1) && !directory.close(mark, for: changed, by: ann, at: 1))
        #expect(!directory.close("0", for: one, by: ann, at: 1))
        #expect(directory.close(mark, for: one, by: ann, at: 1) && !directory.close(mark, for: one, by: ann, at: 1))
        // The time.
        mark = try ask(one, at: 0)
        #expect(directory.close(mark, for: one, by: ann, at: end - 1))
        mark = try ask(one, at: 0)
        #expect(!directory.close(mark, for: one, by: ann, at: end))
        // An overlap, and the pause after it. Bo isn't in it.
        for (other, start) in [(changed, Int64(0)), (two, 10 * end)] {
            mark = try ask(one, at: start)
            #expect(directory.ask(for: other, by: ann, at: start + 1) == .overlap && !directory.close(mark, for: one, by: ann, at: start + 1))
            #expect(directory.ask(for: other, by: ann, at: start + 1) == .paused(end) && directory.ask(for: one, by: ann, at: start + end) == .paused(1))
            guard case .open = directory.ask(for: one, by: bo, at: start + 1) else { return #expect(Bool(false)) }
            mark = try ask(other, at: start + 1 + end)
            #expect(directory.close(mark, for: other, by: ann, at: start + 1 + end))
        }
        // After a restart nobody asked anything.
        mark = try ask(one, at: 0)
        #expect(!PeopleDirectory(configuration).close(mark, for: one, by: ann, at: 1))
        // Somebody who is taken out and let in again has no question either.
        directory.end([ann], at: 1)
        directory.use(configuration, at: 2)
        #expect(!directory.close(mark, for: one, by: ann, at: 3))
        // But that doesn't end a pause.
        _ = try ask(one, at: 3)
        #expect(directory.ask(for: two, by: ann, at: 3) == .overlap)
        directory.end([ann], at: 4)
        #expect(directory.ask(for: one, by: ann, at: 4) == .paused(end - 1))
        directory.use(configuration, at: 5)
        #expect(directory.ask(for: one, by: ann, at: 5) == .paused(end - 2))
        _ = try ask(one, at: 3 + end)
    }

    // MARK: The gate

    @Test func theGateForgetsNothingEarly() {
        let gate = CallbackGate(bits: 1 << 16)
        func check(_ query: String, at time: Int64) -> CallbackGate.Verdict { gate.check(query, hasAttempt: true, person: nil, address: "a", at: time) }
        // Something that is added just before the end of a time span is there for as long again. Asking adds it once more, so each has its own gate.
        let late = CallbackGate.memory - 1
        for time in [late + 1, late + 600, late + CallbackGate.memory] {
            let gate = CallbackGate(bits: 1 << 16)
            for (query, time) in [("code=first", 0), ("code=late", late), ("code=other", CallbackGate.memory)] {
                _ = gate.check(query, hasAttempt: true, person: nil, address: "a", at: time)
            }
            #expect(gate.check("code=late", hasAttempt: true, person: nil, address: "a", at: time) == .used, "\(time)")
        }
        #expect(check("code=a&state=1", at: 0) == .pass)
        #expect(check("code=b&state=1", at: 1) == .used && check("code=a&state=2", at: 1) == .used && check("code=b&state=3", at: 1) == .used)
        #expect(check("code=a&state=4", at: 10 * CallbackGate.memory) == .pass)
        // The clock went back.
        #expect(check("code=a", at: 0) == .used)
        // Without the cookie of a sign-in nothing passes, but it is remembered.
        #expect(gate.check("code=c&state=c", hasAttempt: false, person: nil, address: "b", at: 0) == .used && check("code=c", at: 1) == .used)
    }

    /// Full means that it refuses, and never that it forgets.
    @Test func aFullGateRefusesEverything() {
        let gate = CallbackGate(bits: 64)
        for number in 0..<500 { _ = gate.check("code=\(number)", hasAttempt: false, person: nil, address: nil, at: 0) }
        for number in 0..<600 { #expect(gate.check("code=\(number)", hasAttempt: true, person: nil, address: nil, at: 0) == .used) }
    }

    @Test(arguments: [
        ("code=a+b&state=%41", ["ca b", "sA"]), ("c%6fde=x&%63ode=y", ["cx", "cy"]), ("code=%zz&code=a", ["ca"]), ("code&state", []), ("", []),
        ("codes=a&Code=b&code=a=b", ["ca=b"]),
    ]) func theGateReadsAsSignInDoes(query: String, expected: [String]) {
        #expect(CallbackGate.values(in: query) == expected.map { Array($0.utf8) })
    }

    /// Codes that somebody made up reach the provider only a few times, and Ann isn't kept out.
    @Test func inventedCodesDoNotFloodTheProvider() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            let id = try await world.submit()
            let ann = try await world.browser(of: PeopleWorld.ann)
            let message = try await ann.onlyMessage()
            let before = world.provider.forms.count
            // One question that is asked again and again, and then many.
            let stranger = world.browser()
            func callback(_ code: String) async throws -> String {
                let address = try #require(try await stranger.get(firstPage).location)
                let state = try #require(Form.decode(String(address.split(separator: "?")[1]))["state"])
                return firstPage + "/sign-in/home/callback?" + Form.encode([("code", code), ("state", state), ("iss", world.provider.issuer)])
            }
            let one = try await callback("made-up")
            for number in 0..<20 { _ = try await stranger.copy().get(one + "&x=\(number)") }
            #expect(world.provider.forms.count == before + 1)
            var statuses: Set<Int> = []
            for number in 0..<60 { statuses.insert(try await stranger.get(try await callback("made-up-\(number)")).status) }
            #expect(statuses.contains(429) && world.provider.forms.count <= before + CallbackGate.perAddress)

            _ = try await ann.agree(to: message, as: PeopleWorld.ann)
            try await world.waitForState(id, "sent")
            // And a minute later anybody can sign in again.
            world.time.advance(60)
            #expect(try await world.browser().signIn(as: PeopleWorld.bo).status == 200)
        }
    }

    @Test func strangersShareALimit() {
        let gate = CallbackGate(bits: 1 << 20), ann = PersonID(issuer: "https://id.example.com", subject: "ann-1")
        var passed = 0
        for number in 0..<1000 where gate.check("code=\(number)", hasAttempt: true, person: nil, address: "192.0.2.\(number % 200)", at: 0) == .pass { passed += 1 }
        #expect((CallbackGate.perMinute - 5...CallbackGate.perMinute).contains(passed))
        let own = (0..<100).filter { gate.check("code=ann-\($0)", hasAttempt: true, person: ann, address: "192.0.2.1", at: 0) == .pass }.count
        #expect((CallbackGate.perPerson - 2...CallbackGate.perPerson).contains(own))
    }

    // MARK: Clocks

    /// The provider doesn't ask again, and its clock is ahead, so the old sign-in looks later than the question.
    @Test func aSignInThatWasKnownBeforeProvesNothing() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            let id = try await world.submit()
            world.provider.change { [now = world.time.now] in $0.claims["auth_time"] = "\(now + 4)" }
            let ann = try await world.browser(of: PeopleWorld.ann)
            let message = try await ann.onlyMessage()
            #expect(try await ann.agree(to: message, as: PeopleWorld.ann).text.contains("ask you to sign in again"))
            #expect(try await world.refusal() == "signInTooOld")
            try await world.expectWaiting(id)
        }
    }

    @Test func aSignInFromTheFutureProvesNothing() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            let id = try await world.submit()
            let ann = try await world.browser(of: PeopleWorld.ann)
            let message = try await ann.onlyMessage()
            // Asking takes a second.
            let future = world.time.now + 1 + OwnerDecisions.tolerance + 1
            world.provider.change { $0.claims["auth_time"] = "\(future)" }
            #expect(try await ann.agree(to: message, as: PeopleWorld.ann).text.contains("clock is ahead"))
            #expect(try await world.refusal() == "signInInFuture")
            // Later it isn't in the future any more, but it is still the same.
            world.time.advance(OwnerDecisions.tolerance)
            #expect(try await ann.agree(to: message, as: PeopleWorld.ann).text.contains("ask you to sign in again"))
            #expect(try await world.refusal(2) == "signInTooOld")
            try await world.expectWaiting(id)
        }
    }

    // MARK: One person and the others

    /// Without its task, so that everything waits.
    @Test func nobodyFillsTheQueue() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            let background = try #require(world.mail.background), people = try #require(background.people)
            let decisions = OwnerDecisions(
                directory: people.directory, outbox: try #require(people.outbox), ledger: try #require(background.ledger), log: background.log,
                used: UsedSignIns(dataFolder: world.folder), now: people.now, report: { _ in })
            let ann = PersonID(issuer: "https://id.example.com", subject: "ann-1"), bo = PersonID(issuer: "https://id.example.com", subject: "bo-2")
            let message = OutboxID()
            #expect(decisions.add(.reject(message, by: ann)) && !decisions.add(.reject(message, by: ann)))
            let accepted = (0..<500).filter { _ in decisions.add(.reject(OutboxID(), by: ann)) }.count
            #expect(accepted == OwnerDecisions.share - 1)
            #expect(decisions.answer(for: message.description, to: ann) == .beingChecked)
            for _ in 0..<500 { #expect(decisions.sendingState == nil) }
            #expect(decisions.add(.reject(OutboxID(), by: bo)))

            // Once they are done there is room again.
            decisions.stop()
            await decisions.run()
            #expect(decisions.answer(for: message.description, to: ann) == .refused(.notWaiting))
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
            try await world.smtp.waitUntilHolding()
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
            try await world.waitForSent(1)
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

    /// One person has a limit, and all others together leave room for the server's owner. What was used stays used.
    @Test func onePersonDoesNotUseUpTheRoomOfOthers() async throws {
        let folder = try ReadingServer.makeFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let file = UsedSignIns(dataFolder: folder)
        func person(_ number: Int) -> PersonID { PersonID(issuer: "i", subject: "p\(number)") }
        func write(_ people: Range<Int>) throws {
            let entries = people.flatMap { person in
                (1...UsedSignIns.personLimit).map { #"{"id":"\#(person)-\#($0)","issuer":"i","subject":"p\#(person)","signedInAt":\#($0),"usedAt":100}"# }
            }
            let path = folder + "/" + UsedSignIns.name
            try? FileManager.default.removeItem(atPath: path)
            #expect(FileManager.default.createFile(
                atPath: path, contents: Data(#"{"version":1,"used":[\#(entries.joined(separator: ","))]}"#.utf8), attributes: [.posixPermissions: 0o600]))
        }
        try write(0..<1)
        await #expect(throws: UsedSignIns.Problem.tooMany) { try await file.use("x", of: person(0), signedInAt: 200, at: 200) }
        await #expect(throws: UsedSignIns.Problem.used) { try await file.use("0-1", of: person(0), signedInAt: 200, at: 200) }
        try await file.use("x", of: person(1), signedInAt: 200, at: 200)

        try write(0..<(UsedSignIns.limit / UsedSignIns.personLimit - 1))
        await #expect(throws: UsedSignIns.Problem.tooMany) { try await file.use("y", of: person(50), signedInAt: 200, at: 200) }
        for number in 0..<Int64(UsedSignIns.personLimit) {
            try await file.use("owner-\(number)", of: person(99), signedInAt: 200 + number, at: 200, isOwner: true)
        }
        await #expect(throws: UsedSignIns.Problem.tooMany) { try await file.use("owner", of: person(99), signedInAt: 900, at: 200, isOwner: true) }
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

            // Two questions about the same stop: only the second counts. The first answer comes after another stop, which it isn't for either.
            let first = try await ask(), browser = ann.copy()
            let second = try await ask()
            #expect(try await ann.get(try world.provider.signIn(PeopleWorld.ann, at: second)).status == 200)
            while try await ledger.status().stop != nil { try await pause() }
            let record = try #require(try await world.audit("continueSending", 2).last)
            #expect(record["result"] as? String == "allowed" && record["person"] as? String == "Ann" && record["agent"] is NSNull)
            #expect(try await ann.settled(firstPage).text.contains("Mail can be sent"))
            try await ledger.stop()
            world.time.advance(10)
            _ = try await browser.get(try world.provider.signIn(PeopleWorld.ann, at: first))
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
