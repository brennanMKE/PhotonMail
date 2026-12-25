import MailTestSupport
import AuditLog
import Foundation
import HTTPCore
import MailCore
import OpenIDConnect
import Testing
@testable import PhotonMail

private let firstPage = "/mail/people"

@Suite(.timeLimit(.minutes(1))) struct PeopleTests {
    // MARK: Signing in

    @Test func eachPersonSeesOnlyWhatIsTheirs() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            try await world.submit()
            try await world.submit(#"{"to":["dora@example.net"],"subject":"Sails","text":"Red ones"}"#, by: "mate", in: "boat")
            let ann = try await world.browser(of: PeopleWorld.ann), bo = try await world.browser(of: PeopleWorld.bo)
            let (forAnn, forBo) = (try await ann.get(firstPage), try await bo.get(firstPage))
            #expect(forAnn.status == 200 && forBo.status == 200)
            for (page, own, other) in [
                (forAnn, ["Ann", "work", "helper", "writer", "Boat &lt;b&gt;", "bob@example.com"], ["Bo<", "Bo ", "boat", "mate", "sailor", "Sails", "dora"]),
                (forBo, ["Bo", "boat", "mate", "sailor", "Sails", "dora@example.net"], ["Ann", "<bdi>work", "helper", "writer", "Boat", "bob@", "carol"]),
            ] {
                for text in own { #expect(page.text.contains(text), "\(text)") }
                for text in other { #expect(!page.text.contains(text), "\(text)") }
            }

            // Not even with the address of the page. It is the same answer as for a message that never was.
            let message = try #require(forAnn.link("/messages/"))
            #expect(try await ann.get(message).status == 200)
            let hidden = try await bo.get(message), missing = try await bo.get(firstPage + "/messages/" + String(repeating: "0", count: 32))
            #expect(hidden.status == 404 && hidden.text == missing.text)
        }
    }

    @Test func withoutASessionThereIsOnlyTheSignIn() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            try await world.submit()
            let ann = try await world.browser(of: PeopleWorld.ann)
            let message = try #require(try await ann.get(firstPage).link("/messages/"))
            let stranger = world.browser()
            for path in [firstPage, firstPage + "/", message, firstPage + "/x", firstPage + "//sign-in", firstPage + "/sign-inn"] {
                let page = try await stranger.send("GET", path)
                #expect(page.status == 303 && page.location?.hasPrefix(firstPage + "/sign-in?return_to=") == true, "\(path)")
                #expect(!page.raw.contains("Boat"))
            }
            #expect(try await stranger.send("GET", firstPage + "/sign-in/../messages").status == 404)
            // A script or a program gets no redirect.
            #expect(try await world.request("GET", firstPage, ["Host: \(PeopleWorld.host)"]).response.status == 401)
        }
    }

    /// The person comes back to the page that they wanted, also if they began at the sign-in.
    @Test func theWayBack() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            try await world.submit()
            let message = try #require(try await world.browser(of: PeopleWorld.ann).get(firstPage).link("/messages/"))
            #expect(try await world.browser().signIn(as: PeopleWorld.ann, at: message).text.contains("bob@example.com"))
            #expect(try await world.browser().signIn(as: PeopleWorld.ann, at: firstPage + "/sign-in").text.contains("Your mail"))
        }
    }

    /// The owner finds out who they are, and nobody else gets anything.
    @Test func somebodyWhoIsNotInTheConfigurationIsRefused() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            for _ in 0..<3 {
                let browser = world.browser()
                let page = try await browser.signIn(as: "eve-3")
                #expect(page.status == 403 && !page.text.contains("eve") && browser.cookies.isEmpty)
                #expect(try await browser.send("GET", firstPage).status == 303)
            }
            let reports = world.reports.all.filter { $0.contains("isn't in \"people\"") }
            #expect(reports.count == 1)
            #expect(reports.first?.hasSuffix(#""people": {"name": {"issuer": "https://id.example.com", "subject": "eve-3"}}"#) == true, "\(reports)")
            let lines = try await world.audit("signIn", 3)
            #expect(lines.allSatisfy { $0["result"] as? String == "refused" && $0["reason"] as? String == "unknownPerson" })
            #expect(lines.allSatisfy { $0["subject"] as? String == "eve-3" && $0["person"] is NSNull && $0["agent"] is NSNull && $0["account"] is NSNull })
        }
    }

    /// Strangers can't fill the terminal or the audit log.
    @Test func strangersAreReportedOnlyAFewTimes() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            for number in 0..<30 { #expect(try await world.browser().signIn(as: "stranger-\(number)").status == 403) }
            #expect(world.reports.all.filter { $0.contains("isn't in \"people\"") }.count == PeopleDesk.strangerLimit)
            #expect(world.reports.all.filter { $0.hasPrefix("sign-in: ") }.count <= FewReports.perMinute)
        }
    }

    @Test func aSignInIsWrittenDown() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            _ = try await world.browser(of: PeopleWorld.bo)
            let line = try #require(try await world.audit("signIn", 1).first)
            #expect(line["person"] as? String == "Bo" && line["issuer"] as? String == "https://id.example.com" && line["subject"] as? String == "bo-2")
            #expect(line["result"] as? String == "allowed" && line["agent"] is NSNull && line["account"] is NSNull)
            let text = String(decoding: try #require(FileManager.default.contents(atPath: world.folder + "/audit.jsonl")), as: UTF8.self)
            #expect(!text.contains("bo-2@") && !text.contains("code"))
        }
    }

    /// The provider is a server on 127.0.0.1, asked as in the real program. It gets the client secret and nobody else does.
    @Test func overARealConnectionWithAClientSecret() async throws {
        let time = PeopleWorld.TestTime()
        let provider = try FakeProvider { time.now }
        let folder = try ReadingServer.makeFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try await ReadingServer.makeLedger(in: folder)
        try SignInFile(dataFolder: folder).store(
            "invented-secret", for: .init(name: "home", issuer: provider.issuer, clientID: "photonmail"), owner: geteuid())
        try await provider.serve { transport in
            try await PeopleWorld.run(in: folder, time: time, transport: transport, provider: provider) { (world: PeopleWorld) async throws in
                let ann = try await world.browser(of: PeopleWorld.ann)
                #expect(try await ann.get(firstPage).text.contains("Your mail"))
                #expect(!world.reports.all.contains { $0.contains("invented-secret") })
            }
        }
        #expect(provider.authorizations == ["Basic " + Data("photonmail:invented-secret".utf8).base64EncodedString()])
    }

    @Test func aProviderThatIsDownLetsNobodyIn() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            world.provider.change { $0.isDown = true }
            #expect(try await world.browser().get(firstPage).status == 502)
            // Agents don't need it.
            #expect(try await world.agent("helper", "GET", "/mail/accounts").status == 200)
        }
    }

    // MARK: Agents and people

    @Test func aTokenOpensNoPageAndASessionIsNoToken() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            try await world.submit()
            let ann = try await world.browser(of: PeopleWorld.ann)
            let message = try #require(try await ann.get(firstPage).link("/messages/"))
            let bearer = "Authorization: Bearer \(world.tokens["helper"]!.reveal())"
            for path in [firstPage, message, firstPage + "/sign-in", firstPage + "/sign-out"] {
                for method in ["GET", "POST"] {
                    let page = try await world.request(method, path, ["Host: \(PeopleWorld.host)", bearer, "Origin: \(PeopleWorld.origin)"]).response
                    #expect(page.status == 403 && page.body.isEmpty, "\(method) \(path)")
                    // Not even together with a session.
                    #expect(try await ann.send(method, path, [bearer, "Origin: \(PeopleWorld.origin)"]).status == 403)
                }
            }
            #expect(try await ann.get(firstPage).status == 200)

            // The cookies, and what is in them, as an agent's.
            for path in ["/mail/status", "/mail/accounts", "/mail/accounts/work/operations/\(String(repeating: "0", count: 64))", "/mail/mcp"] {
                #expect(try await ann.send("GET", path).status == 401)
                for value in ann.cookies.values {
                    #expect(try await world.request("GET", path, ["Host: \(PeopleWorld.host)", "Authorization: Bearer \(value)"]).response.status == 401)
                }
            }
        }
    }

    // MARK: Other sites and scripts

    @Test func formsFromOtherSitesAreRefused() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            let ann = try await world.browser(of: PeopleWorld.ann)
            for origin in ["https://evil.example", "null", "http://mail.example.com:8443", "https://mail.example.com", nil] {
                let page = try await ann.copy().post(firstPage + "/sign-out", origin: origin)
                #expect(page.status == 403, "\(origin ?? "none")")
            }
            // A link from elsewhere may only look, and a page of another name isn't this one.
            #expect(try await ann.get(firstPage, ["Sec-Fetch-Site: cross-site"]).status == 200)
            ann.host = "localhost:8443"
            #expect(try await ann.send("GET", firstPage).location == PeopleWorld.origin + firstPage)
            #expect(try await ann.post(firstPage + "/sign-out").status == 403)
            ann.host = "evil.example"
            #expect(try await ann.send("GET", firstPage).status == 403)
        }
    }

    @Test func signingOutEndsTheSessionOfThisBrowser() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            let ann = try await world.browser(of: PeopleWorld.ann)
            #expect(try await ann.post(firstPage + "/sign-out").status == 200)
            #expect(ann.cookies.isEmpty)
            #expect(try await ann.send("GET", firstPage).status == 303)
        }
    }

    @Test func everyAnswerIsProtected() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            try await world.submit()
            let ann = try await world.browser(of: PeopleWorld.ann)
            let message = try #require(try await ann.get(firstPage).link("/messages/"))
            var pages = [try await world.browser().send("GET", firstPage), try await ann.post(firstPage, origin: "https://evil.example")]
            for path in [firstPage, message, firstPage + "/x", firstPage + "/sign-in/home", firstPage + "/sign-in/home/callback?code=x"] {
                pages.append(try await ann.copy().send("GET", path))
            }
            pages.append(try await ann.copy().post(firstPage + "/sign-out"))
            pages.append(try await ann.send("GET", firstPage, ["Authorization: Bearer x"]))
            for page in pages {
                let headers = page.response.headers
                #expect(headers["cache-control"] == "no-store" && headers["x-content-type-options"] == "nosniff", "\(page.raw)")
                #expect(headers["x-frame-options"] == "DENY" && headers["referrer-policy"] == "same-origin")
                let policy = try #require(headers["content-security-policy"])
                #expect(policy.hasPrefix("default-src 'none'") && policy.contains("frame-ancestors 'none'"))
                #expect(!policy.contains("unsafe") && !policy.contains("script-src") && !page.text.contains("<script"))
            }
        }
    }

    @Test func theOnlyStyleIsTheOneInThePolicy() {
        let hash = Data(SHA256Digest.of("\(HTMLPage.style)")).base64EncodedString()
        #expect("\(HTMLPage.security)".contains("style-src 'sha256-\(hash)';"), "\(hash)")
        #expect(!"\(HTMLPage.style)".contains("<"))
    }

    /// Text is never markup, and what can't be seen is shown.
    @Test(arguments: [
        ("<img src=x onerror=alert(1)>", "&lt;img src=x onerror=alert(1)&gt;"), ("\"' &amp;", "&quot;&#39; &amp;amp;"),
        ("a\u{202E}b", "a<mark>U+202E</mark>b"), ("a\u{200B}\u{A0}", "a<mark>U+200B</mark><mark>U+00A0</mark>"), ("a\nb", "a<mark>U+000A</mark>b"),
        ("\u{0}\u{1B}", "<mark>U+0000</mark><mark>U+001B</mark>"), ("e\u{301}", "e\u{301}"), ("<\u{338}", "&lt;<mark>U+0338</mark>"),
        ("e\u{301}\u{301}\u{301}\u{301}", "e\u{301}\u{301}\u{301}<mark>U+0301</mark>"), ("Grüße 日本 😀", "Grüße 日本 😀"),
    ])
    func textIsEscaped(text: String, expected: String) {
        var page = HTMLPage(title: "x")
        let start = page.bytes.count
        page.text(text)
        #expect(Array(page.bytes[start...]) == Array("<bdi>\(expected)</bdi>".utf8), "\(String(decoding: page.bytes[start...], as: UTF8.self))")
    }

    @Test func manyEmptyLinesHideNothing() {
        var page = HTMLPage(title: "x")
        let start = page.bytes.count
        page.lines("a\n\n\nb" + String(repeating: "\n \t", count: 500) + "\nc\n\n\n\n\n")
        #expect(String(decoding: page.bytes[start...], as: UTF8.self)
            == "<div class=\"text\" dir=\"auto\">a\n\n\nb\n\n\n<mark>498 more empty lines</mark>\nc\n\n\n<mark>3 more empty lines</mark></div>")
    }

    /// The spaces would push what follows out of sight.
    @Test func manySpacesHideNothing() {
        let shown = String(repeating: " ", count: HTMLPage.spaceLimit), many = String(repeating: " ", count: 100_000)
        var page = HTMLPage(title: "x")
        let start = page.bytes.count
        page.text("a\(shown)b")
        page.text("a\(many)\u{301}b")
        page.lines("a\(many)b\nc\(many)")
        let mark = "\(shown)<mark>99960 more spaces</mark>"
        #expect(String(decoding: page.bytes[start...], as: UTF8.self) == "<bdi>a\(shown)b</bdi><bdi>a\(mark)<mark>U+0301</mark>b</bdi>"
            + "<div class=\"text\" dir=\"auto\">a\(mark)b\nc\(mark)</div>")
    }

    @Test func theMessageIsShownAsItWouldGoOut() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            try await world.submit("{\"to\":[\"bob@example.com\"],\"cc\":[\"dan@example.com\"],\"bcc\":[\"carol@example.org\"],"
                + "\"subject\":\"<b>Boat\",\"text\":\"Pay <script>alert(1)</script>\\u200bnow\"}")
            let ann = try await world.browser(of: PeopleWorld.ann)
            let page = try await ann.get(try #require(try await ann.get(firstPage).link("/messages/")))
            for part in [
                "bob@example.com", "dan@example.com", "Bcc, not seen by the others", "carol@example.org", "&lt;b&gt;Boat",
                "Pay &lt;script&gt;alert(1)&lt;/script&gt;<mark>U+200B</mark>now", "Warning: the text has characters that can't be seen", "ann@example.com",
            ] { #expect(page.text.contains(part), "\(part)\n\(page.text)") }
        }
    }

    // MARK: Taking somebody out

    private static let boLine = #""Bo": {"issuer": "https://id.example.com", "subject": "bo-2""#

    @Test func shuttingSomebodyOutEndsEverythingAtOnce() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            let id = try await world.submit()
            try await world.submit(by: "mate", in: "boat")
            let ann = try await world.browser(of: PeopleWorld.ann), bo = try await world.browser(of: PeopleWorld.bo)
            let key = try await SignInFile(dataFolder: world.folder).prepare().cookieKey

            let change = try world.mail.apply(world.configuration { $0.replacing(Self.boLine, with: Self.boLine + #", "revoked": true"#) })
            #expect(change.peopleOut == ["Bo"] && change.revoked == ["m1"] && "\(change)".hasPrefix(#"shut out "Bo"; revoked token: "m1""#))
            #expect(try await bo.send("GET", firstPage).status == 303)
            #expect(try await world.agent("mate", "GET", "/mail/status").status == 401)
            #expect(try await world.browser().signIn(as: PeopleWorld.bo).status == 403)
            let line = try #require(try await world.audit("drop", 1).first)
            #expect(line["person"] as? String == "Bo" && line["agent"] as? String == "mate" && line["account"] as? String == "boat" && line["digest"] is String)

            // Ann notices nothing.
            #expect(try await ann.get(firstPage).text.contains("Boat"))
            #expect(try await world.state(id) == "waiting_for_approval")
            // And after a restart no cookie from before works, whoever is in the file then.
            while try await SignInFile(dataFolder: world.folder).prepare().cookieKey == key { try await pause() }
        }
    }

    /// Without the person their accounts have to go too, which needs a restart. That doesn't wait for one.
    @Test func removingSomebodyDoesNotWaitForARestart() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            try await world.submit(by: "mate", in: "boat")
            let bo = try await world.browser(of: PeopleWorld.bo)
            // Even if Ann gets the account and the agent keeps its token.
            let new = try world.configuration { text in
                text.replacing(",\n   " + Self.boLine + "}", with: "").replacing(#""person": "Bo""#, with: #""person": "Ann""#)
            }
            #expect(new.people.map(\.name) == ["Ann"])
            let refusal = try #require(throws: ConfiguredMail.Refusal.self) { try world.mail.apply(new) }
            #expect(refusal.peopleOut == ["Bo"] && refusal.revoked == ["m1"] && refusal.reason == .needsRestart([#"accounts ("boat")"#]))
            #expect(try await bo.send("GET", firstPage).status == 303)
            #expect(try await world.agent("mate", "GET", "/mail/status").status == 401)
            _ = try await world.audit("drop", 1)
            // Until then Ann doesn't have the account.
            #expect(try await !world.browser(of: PeopleWorld.ann).get(firstPage).text.contains("boat"))
            // The same file once more changes nothing.
            #expect(try #require(throws: ConfiguredMail.Refusal.self) { try world.mail.apply(new) }.peopleOut == [])
        }
    }

    /// Another human under the same name gets nothing of the one before.
    @Test func anotherIdentityIsAnotherPerson() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            let bo = try await world.browser(of: PeopleWorld.bo)
            let refusal = try #require(throws: ConfiguredMail.Refusal.self) {
                try world.mail.apply(world.configuration { $0.replacing("bo-2", with: "bo-9") })
            }
            #expect(refusal.reason == .needsRestart([#"people ("Bo")"#]) && refusal.peopleOut == ["Bo"] && refusal.revoked == ["m1"])
            #expect(try await bo.send("GET", firstPage).status == 303)
            #expect(try await world.browser().signIn(as: "bo-9").status == 403)
        }
    }

    /// Somebody who comes back has to sign in again: a cookie that was copied before stays useless.
    @Test func comingBackNeedsANewSignIn() async throws {
        let shutOut = { (text: String) in text.replacing(Self.boLine, with: Self.boLine + #", "revoked": true"#) }
        // Without tokens, because a revoked one can't come back.
        let bare = { (text: String) in text.replacing(/"tokens": \[\{"id": "m1"[^\]]*\]/, with: #""tokens": []"#) }
        try await PeopleWorld.run(change: bare) { (world: PeopleWorld) async throws in
            let bo = try await world.browser(of: PeopleWorld.bo)
            #expect(try world.mail.apply(world.configuration { shutOut(bare($0)) }).peopleOut == ["Bo"])
            let change = try world.mail.apply(world.configuration(bare))
            #expect(change.peopleIn == ["Bo"] && "\(change)" == #"let in "Bo""#)
            #expect(try await bo.send("GET", firstPage).status == 303)
            world.time.advance(1)
            #expect(try await bo.send("GET", firstPage).status == 303)
            #expect(try await world.browser().signIn(as: PeopleWorld.bo).status == 200)
        }
    }

    @Test func aSessionEndsByItself() async throws {
        try await PeopleWorld.run { (world: PeopleWorld) async throws in
            let ann = try await world.browser(of: PeopleWorld.ann)
            world.time.advance(8 * 3600 - 1)
            #expect(try await ann.send("GET", firstPage).status == 200)
            world.time.advance(1)
            #expect(try await ann.send("GET", firstPage).status == 303)
        }
    }

    // MARK: Files

    /// Cookies outlive a restart, but not a new key.
    @Test func theKeyIsKept() async throws {
        let folder = try ReadingServer.makeFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try await ReadingServer.makeLedger(in: folder)
        var cookies: [String: String] = [:]
        try await PeopleWorld.run(in: folder) { cookies = try await $0.browser(of: PeopleWorld.ann).cookies }
        for isKept in [true, false] {
            if !isKept { try await SignInFile(dataFolder: folder).replaceKey() }
            try await PeopleWorld.run(in: folder) { (world: PeopleWorld) async throws in
                let ann = world.browser()
                ann.cookies = cookies
                #expect(try await ann.send("GET", firstPage).status == (isKept ? 200 : 303))
            }
        }
    }

    /// Agents don't need the file, so they go on without it.
    @Test func withADamagedFileNobodySignsIn() async throws {
        let folder = try ReadingServer.makeFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try await ReadingServer.makeLedger(in: folder)
        #expect(FileManager.default.createFile(atPath: folder + "/sign-in", contents: Data("{".utf8), attributes: [.posixPermissions: 0o600]))
        try await PeopleWorld.run(in: folder) { (world: PeopleWorld) async throws in
            #expect(try await world.browser().get(firstPage).status == 401)
            #expect(try await world.agent("helper", "GET", "/mail/accounts").status == 200)
            #expect(world.reports.all.contains { $0.hasPrefix("nobody can sign in, because of the file") && $0.contains("damaged") })
        }
    }

    /// Without people everything is as before: the path is like any other without a token.
    @Test func withoutPeopleThereAreNoPages() async throws {
        try await MailServer.run { mail in
            for path in [firstPage, firstPage + "/sign-in"] {
                let client = await TestClient(mail.listener)
                try await client.send("GET", path, headers: ["Connection: close"])
                TokenTests.expectRefusal(try await client.read())
            }
        }
    }
}
