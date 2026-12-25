import Foundation
import HTTPCore
import MailCore
import Policy
import Testing
@testable import PhotonMail

func checkConfiguration(_ bytes: [UInt8]) -> ConfigurationCheck {
    ByteBuffer(bytes: bytes).withReadableSpan { MailConfiguration.check($0) }
}

/// The one in docs/, which the owner copies.
func exampleConfiguration() throws -> String {
    let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return try String(contentsOf: root.appending(path: "docs/example-config.json"), encoding: .utf8)
}

/// Small enough to change one thing in it.
private let small = """
    {"version": 1, "dataFolder": "/var/lib/photonmail",
     "groups": {"Boats": ["ann@example.com", {"domain": "example.org", "subdomains": true}]},
     "accounts": {"work": {"address": "me@example.com", "user": "me",
       "imap": {"server": "imap.example.com", "port": 993}, "smtp": {"server": "smtp.example.com", "port": 465}, "recipientsPerDay": 60}},
     "roles": {"support": {"account": "work", "actions": ["headers", "send"], "folders": ["Support"], "people": ["Boats"],
       "age": {"days": 30}, "send": {"recipients": ["bo@example.com"], "approval": "always", "replyOnly": true}}},
     "agents": {"helper": {"roles": ["support"]}}}
    """

private func check(replacing old: String = "", with new: String = "") -> ConfigurationCheck {
    if old.isEmpty { return checkConfiguration(Array(small.utf8)) }
    precondition(small.components(separatedBy: old).count == 2, "\(old) must be there once")
    return checkConfiguration(Array(small.replacingOccurrences(of: old, with: new).utf8))
}

@Suite(.timeLimit(.minutes(1))) struct ConfigurationTests {
    @Test func theExampleIsRight() throws {
        let check = checkConfiguration(Array(try exampleConfiguration().utf8))
        #expect(check.problems == [])
        let configuration = try #require(check.configuration)
        #expect(configuration.agents.map(\.name) == ["helper", "backup-monitor"])
        #expect(configuration.roles.map(\.name) == ["support", "boats", "notifier"])
    }

    @Test func everyPartIsRead() throws {
        let result = check()
        #expect(result.problems == [])
        let configuration = try #require(result.configuration)
        let work = try AccountName("work")
        let boats = try PeopleGroup(
            name: "Boats", members: [.address("ann@example.com"), .domain("example.org", includingSubdomains: true)])
        // The numbers that aren't in the file are the defaults of Policy.
        let sending = try SendLimits(recipients: .only([.address("bo@example.com")]), repliesOnly: true, approval: .always)
        let role = try Role(
            name: "support", account: work, actions: [.headers, .send], folders: .only([FolderName("Support")]),
            people: .only([boats]), age: .atMost(seconds: 30 * 86400), sending: sending)
        #expect(configuration.groups == [boats])
        #expect(configuration.roles == [role])
        #expect(configuration.agents == [.init(name: "helper", roles: [role])])
        let account = try #require(configuration.accounts.first)
        #expect(account.name == work && account.address.description == "me@example.com" && account.user == "me")
        #expect(account.imap == .init(name: "imap.example.com", port: 993))
        #expect(account.smtp == .init(name: "smtp.example.com", port: 465))
        #expect(account.limit?.recipientsPerDay == 60)
        #expect(configuration.dataFolder == "/var/lib/photonmail")
    }

    @Test func wordsForNoLimit() throws {
        let text = small.replacingOccurrences(of: #"["Support"]"#, with: #""any""#)
            .replacingOccurrences(of: #""people": ["Boats"]"#, with: #""people": "anyone""#)
            .replacingOccurrences(of: #"{"days": 30}"#, with: #""any""#)
            .replacingOccurrences(of: #"["bo@example.com"]"#, with: #""anyone""#)
        let role = try #require(checkConfiguration(Array(text.utf8)).configuration?.roles.first)
        #expect(role.folders == .any && role.people == .anyone && role.age == .any && role.sending?.recipients == .anyone)
    }

    /// Each of these is one error at one place.
    @Test(arguments: [
        // What would allow more has to be said.
        (#""folders": ["Support"], "#, "", "roles.support", "\"folders\" is missing"),
        (#""people": ["Boats"],"#, "", "roles.support", "\"people\" is missing"),
        (#""age": {"days": 30}, "#, "", "roles.support", "\"age\" is missing"),
        (#""recipients": ["bo@example.com"], "#, "", "roles.support.send", "\"recipients\" is missing"),
        (#""approval": "always", "#, "", "roles.support.send", "\"approval\" is missing"),
        (#", "replyOnly": true"#, "", "roles.support.send", "\"replyOnly\" is missing"),
        (#", "subdomains": true"#, "", "groups.Boats[1]", "\"subdomains\" is missing"),
        (#""version": 1,"#, "", "", "\"version\" is missing"), (#""version": 1"#, #""version": 2"#, "version", "version 1"),
        (#", "port": 993"#, "", "accounts.work.imap", "\"port\" is missing"),
        // Unknown and repeated keys.
        (#""folders""#, #""folder""#, "roles.support.folder", "did you mean \"folders\""),
        (#""replyOnly": true"#, #""replyOnly": true, "bccAllowed": true"#, "roles.support.send.bccAllowed", "no such key"),
        (#""user": "me""#, #""user": "me", "\u0075ser": "you""#, "accounts.work.user", "already"),
        (#""agents": {"#, #""agents": {"helper": {"roles": []}, "#, "agents.helper", "already"),
        // Names that don't exist.
        (#""people": ["Boats"]"#, #""people": ["Boat"]"#, "roles.support.people[0]", "no group \"Boat\"; did you mean \"Boats\""),
        (#""account": "work""#, #""account": "home""#, "roles.support.account", "no account \"home\""),
        (#""roles": ["support"]"#, #""roles": ["admin"]"#, "agents.helper.roles[0]", "no role \"admin\""),
        (#""headers","#, #""raed","#, "roles.support.actions[0]", "no action \"raed\"; did you mean \"read\""),
        // Wrong values.
        (#"["Support"]"#, #""Support""#, "roles.support.folders", "must be a list of folders, or \"any\""),
        (#"["Support"]"#, #"[""]"#, "roles.support.folders[0]", "can't be empty"),
        (#"["Support"]"#, #"["a\u0000b"]"#, "roles.support.folders[0]", "control characters"),
        (#""people": ["Boats"]"#, #""people": "any""#, "roles.support.people", "\"anyone\""),
        (#"{"days": 30}"#, "30", "roles.support.age", "must be \"any\" or an object"),
        (#"{"days": 30}"#, "null", "roles.support.age", "must be"),
        ("30}", "0}", "roles.support.age.days", "from 1 to 36600"), ("30}", "9223372036854775807}", "roles.support.age.days", "from 1"),
        ("30}", "-30}", "roles.support.age.days", "from 1"), ("30}", "30.5}", "roles.support.age.days", "plain"),
        (#""always""#, #""Always""#, "roles.support.send.approval", "\"always\" or \"never\""),
        (#""replyOnly": true"#, #""replyOnly": "true""#, "roles.support.send.replyOnly", "true or false"),
        (#""replyOnly": true"#, #""replyOnly": true, "recipientsPerDay": 501"#, "roles.support.send.recipientsPerDay", "1 to 500"),
        (#""replyOnly": true"#, #""replyOnly": true, "recipientsPerHour": 0"#, "roles.support.send.recipientsPerHour", "1 to 500"),
        (#""replyOnly": true"#, #""replyOnly": true, "recipientsPerMessage": null"#, "roles.support.send.recipientsPerMessage", "number"),
        (#""ann@example.com""#, #""example.com""#, "groups.Boats[0]", "bare address"),
        (#""ann@example.com""#, #""*@example.com x""#, "groups.Boats[0]", "bare address"),
        (#""ann@example.com""#, "7", "groups.Boats[0]", "must be an address"),
        (#""example.org""#, #""org""#, "groups.Boats[1].domain", "too wide"),
        (#""me@example.com""#, #""Me <me@example.com>""#, "accounts.work.address", "bare address"),
        (#""user": "me""#, #""user": """#, "accounts.work.user", "empty"),
        (#""user": "me""#, #""user": "a\r\nb""#, "accounts.work.user", "control"),
        (#""imap.example.com""#, #""imap.example.com:993""#, "accounts.work.imap.server", "name of a server"),
        (#""imap.example.com""#, #""192.0.2.1""#, "accounts.work.imap.server", "name of a server"),
        ("993", "65536", "accounts.work.imap.port", "1 to 65535"), ("993", "0", "accounts.work.imap.port", "1 to 65535"),
        (#""recipientsPerDay": 60"#, #""recipientsPerDay": 501"#, "accounts.work.recipientsPerDay", "1 to 500"),
        (#""recipientsPerDay": 60"#, #""recipientsPerDay": 0"#, "accounts.work.recipientsPerDay", "1 to 500"),
        (#""recipientsPerDay": 60"#, #""recipientsPerDay": "60""#, "accounts.work.recipientsPerDay", "number"),
        (#""recipientsPerDay": 60"#, #""recipientsPerHour": 60"#, "accounts.work.recipientsPerHour", "no such key"),
        (#""/var/lib/photonmail""#, #""photonmail""#, "dataFolder", "absolute path"),
        (#""/var/lib/photonmail""#, #""~/photonmail""#, "dataFolder", "absolute path"),
        (#""/var/lib/photonmail""#, #""/var/../lib""#, "dataFolder", "absolute path"),
        (#""/var/lib/photonmail""#, #""/var/lib/.""#, "dataFolder", "absolute path"),
        (#""/var/lib/photonmail""#, #""//""#, "dataFolder", "absolute path"),
        (#""/var/lib/photonmail""#, #""""#, "dataFolder", "empty"),
        (#""/var/lib/photonmail""#, #""/var\u0000/lib""#, "dataFolder", "control"),
        (#""/var/lib/photonmail""#, "7", "dataFolder", "must be text"),
        // Rules about more than one value.
        (#""headers", "send""#, #""headers""#, "roles.support.send", "isn't in its actions"),
        (#""always""#, #""never", "x": 1"#, "roles.support.send.x", "no such key"),
        (#""work": {"address""#, #""": {"address""#, "accounts.\"\"", "can't be empty"),
    ] as [(String, String, String, String)])
    func mistakes(old: String, new: String, path: String, message: String) throws {
        let result = check(replacing: old, with: new)
        #expect(result.configuration == nil)
        let errors = result.problems.filter { $0.severity == .error }
        // Renaming or dropping something can leave a second error behind.
        let found = errors.first { $0.path == path && $0.message.contains(message) }
        #expect(found != nil, "\(errors)")
    }

    @Test func sendingWithoutApprovalNeedsAddresses() {
        for recipients in [#""anyone""#, "[]", #"[{"domain": "example.com", "subdomains": false}]"#] {
            let text = small.replacingOccurrences(of: #"["bo@example.com"]"#, with: recipients)
                .replacingOccurrences(of: #""always""#, with: #""never""#)
            let result = checkConfiguration(Array(text.utf8))
            #expect(result.problems.map(\.path) == ["roles.support.send.recipients"] && result.configuration == nil)
        }
        #expect(check(replacing: #""always""#, with: #""never""#).configuration != nil)
    }

    /// Whoever may send needs the limit of the account and the folder. Each error says what to add and where.
    @Test func sendingNeedsTheLimitOfTheAccountAndTheFolder() throws {
        let noLimit = check(replacing: #", "recipientsPerDay": 60"#)
        #expect(noLimit.configuration == nil && noLimit.problems.map(\.path) == ["accounts.work"])
        let message = try #require(noLimit.problems.first?.message)
        #expect(message.hasPrefix(#""recipientsPerDay" is missing: the role "support" may send for this account"#))
        #expect(message.hasSuffix(#"from 1 to 500; for example "recipientsPerDay": 100"#))
        let noFolder = check(replacing: #", "dataFolder": "/var/lib/photonmail""#)
        #expect(noFolder.configuration == nil && noFolder.problems.map(\.path) == [""])
        #expect(noFolder.problems.first?.message.contains(#""dataFolder" is missing: the role "support" may send"#) == true)

        // Also if no agent has the role yet. One error for each account that needs it, and none for the others.
        let sender = #"{"account": "work", "actions": ["send"], "folders": [], "people": [], "age": "any", "#
            + #""send": {"recipients": [], "approval": "always", "replyOnly": false}}"#
        let server = #"{"address": "me@example.com", "user": "me", "imap": {"server": "a.example.com", "port": 993}, "smtp": {"server": "a.example.com", "port": 465}}"#
        let more = small.replacingOccurrences(of: #", "recipientsPerDay": 60"#, with: "")
            .replacingOccurrences(of: #""accounts": {"#, with: #""accounts": {"unused": \#(server), "other": \#(server), "#)
            .replacingOccurrences(
                of: #""roles": {"support""#,
                with: #""roles": {"second": \#(sender), "third": \#(sender.replacingOccurrences(of: "work", with: "other")), "support""#)
        #expect(checkConfiguration(Array(more.utf8)).problems.map(\.path) == ["accounts.other", "accounts.work"])

        // Without sending, neither is needed, but both may be there.
        let send = #", "send": {"recipients": ["bo@example.com"], "approval": "always", "replyOnly": true}"#
        let reading = small.replacingOccurrences(of: #""headers", "send""#, with: #""headers""#).replacingOccurrences(of: send, with: "")
        #expect(checkConfiguration(Array(reading.utf8)).configuration?.accounts.first?.limit?.recipientsPerDay == 60)
        let neither = reading.replacingOccurrences(of: #", "recipientsPerDay": 60"#, with: "")
            .replacingOccurrences(of: #", "dataFolder": "/var/lib/photonmail""#, with: "")
        let configuration = try #require(checkConfiguration(Array(neither.utf8)).configuration)
        #expect(configuration.accounts.first?.limit == nil && configuration.dataFolder == nil)
        #expect(!CheckReport(checkConfiguration(Array(neither.utf8))).text.contains("Sending\n"))
    }

    /// With `/` at its end, a symbolic link would be followed.
    @Test func theFolderHasNoSlashAtItsEnd() {
        let result = check(replacing: "/var/lib/photonmail", with: "/var/lib/photonmail//")
        #expect(result.configuration?.dataFolder == "/var/lib/photonmail")
    }

    @Test func anAgentHasOneRoleForEachAccount() {
        let second = #""roles": {"other": {"account": "work", "actions": [], "folders": [], "people": [], "age": "any"}, "support""#
        let text = small.replacingOccurrences(of: #""roles": {"support""#, with: second)
        #expect(checkConfiguration(Array(text.utf8)).configuration != nil)
        let both = checkConfiguration(Array(text.replacingOccurrences(of: #"["support"]"#, with: #"["support", "other"]"#).utf8))
        #expect(both.configuration == nil)
        #expect(both.problems.contains { $0.path == "agents.helper.roles[1]" && $0.message.contains("one role for each account") })
    }

    @Test func severalMistakesAndTheirPlaces() {
        // CRLF, a lone CR and characters of several bytes.
        let result = checkConfiguration(Array("{\"version\": 1,\r\n \"groups\": {\"é😀\": 1},\r\"accounts\": [], \"agents\": {},\n\"roles\": 2, \"x\": 3}".utf8))
        #expect(result.problems.map { "\($0.line):\($0.column) \($0.path)" } == [
            "2:19 groups.\"é😀\"", "3:13 accounts", "4:10 roles", "4:13 x",
        ])
    }

    /// The message says where the secret is and what to do, and never what it is.
    @Test(arguments: ["password", "Password", "pass_word", "imapPassword", "token", "access-token", "clientSecret", "apiKey", "pass", "pwd"])
    func secretsAreRefused(key: String) {
        for value in [#""hunter2""#, #"{"hunter2": "hunter2"}"#, #"["hunter2"]"#] {
            for place in [#""user": "me""#, #""account": "work""#, #""roles": ["support"]"#, #""version": 1"#] {
                let result = check(replacing: place, with: "\(place), \"\(key)\": \(value)")
                #expect(result.problems.count == 1 && result.configuration == nil)
                #expect(result.problems.first?.message.contains("don't belong in this file") == true)
                #expect(!CheckReport(result).text.contains("hunter2"))
            }
        }
        // Also where only the value is wrong, and where the text isn't JSON.
        for (old, new) in [
            (#"{"roles": ["support"]}"#, #""hunter2""#), (#""me@example.com""#, #""hunter2""#), (#""smtp.example.com""#, #""u:hunter2@h""#),
            (#""user": "me""#, #""user": "me", "password": hunter2"#), (#""always""#, #""hunter2""#), ("465", #""hunter2""#),
        ] {
            let result = check(replacing: old, with: new)
            #expect(result.configuration == nil && !CheckReport(result).text.contains("hunter2"))
        }
    }

    @Test func warnings() {
        func warnings(_ old: String, _ new: String) -> [String] {
            let result = check(replacing: old, with: new)
            #expect(result.configuration != nil && result.problems.allSatisfy { $0.severity == .warning })
            return result.problems.map { "\($0.path): \($0.message)" }
        }
        #expect(warnings(#""groups": {"#, #""groups": {"Cars": [], "#) == ["groups.Cars: no role uses this group"])
        #expect(warnings(#"["support"]"#, "[]") == [
            "roles.support: no agent has this role", "agents.helper.roles: the agent has no role, so it can do nothing",
        ])
        #expect(warnings(#"["support"]"#, #"["support", "support"]"#) == ["agents.helper.roles[1]: this is in the list already"])
        #expect(warnings(#"["Support"]"#, #"["INBOX", "Support", "inbox"]"#) == ["roles.support.folders[2]: this is in the list already"])
        #expect(warnings(#""ann@example.com","#, #""ann@example.com", "Ann@Example.com","#) == ["groups.Boats[1]: this is in the list already"])
        // A Cyrillic letter in the name, and one in the domain.
        #expect(warnings(#""ann@example.com","#, #""\u0430nn@example.com","#) == [
            "groups.Boats[0]: has characters that aren't plain letters, digits or signs (U+0430); make sure that it is who you mean"])
        #expect(warnings(#""ann@example.com","#, #"{"domain": "ex\u0430mple.com", "subdomains": false},"#).first?.contains("domain: has characters") == true)
        #expect(warnings("993", "143").first?.contains("without TLS") == true)
        #expect(warnings("465", "587").first?.contains("without TLS") == true)
    }

    /// Composed and decomposed `é`, another case, and a character that can't be seen.
    @Test(arguments: [("é", "e\\u0301"), ("Crew", "crew"), ("Crew", "Cr\\u200bew"), ("Crew", "Crew "), ("Crew", "\\u202ECrew")])
    func namesThatLookAlike(one: String, other: String) throws {
        let result = check(replacing: #""groups": {"#, with: "\"groups\": {\"\(one)\": [], \"\(other)\": [], ")
        #expect(result.configuration?.groups.count == 3)
        #expect(result.problems.contains { $0.message.contains("looks like") })
        // And one doesn't stand for the other.
        let use = small.replacingOccurrences(of: #""Boats": "#, with: "\"\(one)\": ")
            .replacingOccurrences(of: #""people": ["Boats"]"#, with: "\"people\": [\"\(other)\"]")
        #expect(checkConfiguration(Array(use.utf8)).problems.contains { $0.message.contains("there is no group") })
    }

    /// Damaged files: no crash, a configuration exactly if there is no error, and nothing accepted
    /// that isn't JSON for others too.
    @Test func damagedFiles() throws {
        let example = Array(try exampleConfiguration().utf8)
        let fragments = ["\"", "\\", "{", "}", "[", "]", ",", ":", "\\u0000", "\\ud800", "\u{0}", "\n", "1e9", "-", "null", "\"any\"", "\u{202E}", "\"version\": 1,"]
            .map { Array($0.utf8) }
        var accepted = 0
        for round in 0..<1500 as Range<UInt64> {
            var random = Seeded(state: 35 &+ round &* 0xD6E8_FEB8_6659_FD93)
            var bytes = example
            for _ in 0..<Int.random(in: 1...3, using: &random) where !bytes.isEmpty {
                let place = Int.random(in: 0..<bytes.count, using: &random)
                let range = place..<min(place + Int.random(in: 1...30, using: &random), bytes.count)
                switch Int.random(in: 0..<6, using: &random) {
                case 0: bytes[place] ^= 1 << UInt8.random(in: 0..<8, using: &random)
                case 1: bytes[place] = .random(in: 0...255, using: &random)
                case 2: bytes.removeSubrange(range)
                case 3: bytes.insert(contentsOf: bytes[range], at: Int.random(in: 0...bytes.count, using: &random))
                case 4: bytes.insert(contentsOf: fragments.randomElement(using: &random)!, at: place)
                default: bytes.removeSubrange(place...)
                }
            }
            let result = checkConfiguration(bytes)
            let isUsable = result.configuration != nil
            #expect(isUsable == (result.count(.error) == 0), "round \(round)")
            #expect(result.problems.allSatisfy { $0.line >= 1 && $0.column >= 1 }, "round \(round)")
            let report = CheckReport(result)
            #expect(report.isUsable == isUsable, "round \(round)")
            #expect(!report.text.unicodeScalars.contains { $0 != "\n" && ($0.value < 0x20 || $0 == "\u{202E}") }, "round \(round)")
            if isUsable {
                accepted += 1
                #expect(throws: Never.self, "round \(round)") { try JSONSerialization.jsonObject(with: Data(bytes)) }
            }
        }
        // Some damage only changes a name or a space, so both ways were tested.
        #expect((1..<1400).contains(accepted))
    }
}

/// SplitMix64.
private struct Seeded: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
