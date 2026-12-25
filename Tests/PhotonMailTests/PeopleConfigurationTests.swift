import Foundation
import Testing
@testable import PhotonMail

private let hashA = String(repeating: "a", count: 64), hashB = String(repeating: "b", count: 64)

/// Two people, each with an account and an agent.
let peopleText = """
    {"version": 1, "dataFolder": "/var/lib/photonmail",
     "listen": {"address": "127.0.0.1", "port": 8443, "names": ["mail.example.com"], "certificate": "c.pem", "privateKey": "k.pem"},
     "signIn": {"address": "https://mail.example.com:8443", "providers": {"home": {"issuer": "https://id.example.com", "clientID": "photonmail"}}},
     "people": {"Ann": {"issuer": "https://id.example.com", "subject": "ann-1", "owner": true},
       "Bo": {"issuer": "https://id.example.com", "subject": "bo-2"}},
     "groups": {},
     "accounts": {
       "work": {"address": "ann@example.com", "user": "ann", "person": "Ann", "recipientsPerDay": 60,
         "imap": {"server": "imap.example.com", "port": 993}, "smtp": {"server": "smtp.example.com", "port": 465}},
       "boat": {"address": "bo@example.org", "user": "bo", "person": "Bo", "recipientsPerDay": 60,
         "imap": {"server": "imap.example.org", "port": 993}, "smtp": {"server": "smtp.example.org", "port": 465}}},
     "roles": {
       "writer": {"account": "work", "actions": ["headers", "send"], "folders": "any", "people": "anyone", "age": "any",
         "send": {"recipients": "anyone", "approval": "always", "replyOnly": false}},
       "sailor": {"account": "boat", "actions": ["headers", "send"], "folders": "any", "people": "anyone", "age": "any",
         "send": {"recipients": "anyone", "approval": "always", "replyOnly": false}}},
     "agents": {"helper": {"roles": ["writer"], "tokens": [{"id": "h1", "sha256": "\(hashA)"}]},
       "mate": {"roles": ["sailor"], "tokens": [{"id": "m1", "sha256": "\(hashB)"}]}}}
    """

func checkPeople(_ changes: (old: String, new: String)...) -> ConfigurationCheck {
    var text = peopleText
    for (old, new) in changes {
        precondition(text.components(separatedBy: old).count == 2, "\(old) must be there once")
        text = text.replacingOccurrences(of: old, with: new)
    }
    return checkConfiguration(Array(text.utf8))
}

private let bo = #""Bo": {"issuer": "https://id.example.com", "subject": "bo-2""#
private let provider = #""home": {"issuer": "https://id.example.com", "clientID": "photonmail"}"#
private let address = "https://mail.example.com:8443"

@Suite(.timeLimit(.minutes(1))) struct PeopleConfigurationTests {
    @Test func everyPartIsRead() throws {
        let check = checkPeople()
        #expect(check.problems == [])
        let configuration = try #require(check.configuration)
        #expect(configuration.people == [
            .init(name: "Ann", id: PersonID(issuer: "https://id.example.com", subject: "ann-1"), isOwner: true, isRevoked: false),
            .init(name: "Bo", id: PersonID(issuer: "https://id.example.com", subject: "bo-2"), isOwner: false, isRevoked: false),
        ])
        #expect(configuration.signIn == .init(
            address: address, providers: [.init(name: "home", issuer: "https://id.example.com", clientID: "photonmail")]))
        #expect(configuration.accounts.map(\.person) == ["Ann", "Bo"])
        #expect(configuration.agents.map { configuration.person(of: $0)?.name } == ["Ann", "Bo"])
    }

    /// Without people nothing is different from before.
    @Test func aFileWithoutPeopleHasNone() throws {
        let configuration = try #require(checkConfiguration(Array(try exampleConfiguration().utf8)).configuration)
        #expect(configuration.people.isEmpty && configuration.signIn == nil && configuration.accounts.allSatisfy { $0.person == nil })
        #expect(configuration.agents.allSatisfy { configuration.person(of: $0) == nil })
    }

    @Test(arguments: [
        // Whose an account is has to be said, and to exist.
        (#""person": "Ann", "#, "", "accounts.work", "\"person\" is missing"),
        (#""person": "Ann""#, #""person": "Cleo""#, "accounts.work.person", "there is no person"),
        (#""roles": ["writer"]"#, #""roles": ["writer", "sailor"]"#, "agents.helper", "only use the accounts of one person"),
        // One owner.
        (#", "owner": true"#, "", "people", "nobody is the owner"),
        (bo, bo + #", "owner": true"#, "people", "only one person can be the owner"),
        // Never two names for one person, and never a provider that isn't listed.
        ("bo-2", "ann-1", "people.Bo", "the same person as"),
        (bo, #""Bo": {"issuer": "https://id.example.org", "subject": "bo-2""#, "people.Bo.issuer", "no provider"),
        (#", "subject": "bo-2""#, "", "people.Bo", "\"subject\" is missing"),
        ("bo-2", "bö", "people.Bo.subject", "only ASCII"),
        (bo, bo + #", "email": "bo@example.org""#, "people.Bo.email", "no such key"),
        // The address.
        (address, "http://mail.example.com:8443", "signIn.address", "must be like"),
        (address, "https://mail.example.com:8443/", "signIn.address", "must be like"),
        (address, "https://Mail.example.com:8443", "signIn.address", "must be like"),
        (address, "https://mail.example.com", "signIn", "leads to port 443"),
        (address, "https://other.example.com:8443", "signIn", "must be one of the \"names\""),
        // Providers.
        (provider, "", "signIn.providers", "at least one provider"),
        (provider, #""Home": {"issuer": "https://id.example.com", "clientID": "photonmail"}"#, "signIn.providers.Home", "lower case"),
        (provider, #""home": {"issuer": "http://127.0.0.1:9000", "clientID": "photonmail"}"#, "signIn.providers.home.issuer", "https address"),
        (provider, provider + #", "two": {"issuer": "https://id.example.com", "clientID": "x"}"#, "signIn.providers.two", "has this issuer already"),
        // What signing in needs.
        (#""dataFolder": "/var/lib/photonmail","#, "", "signIn", "\"dataFolder\" is missing"),
        (#", "certificate": "c.pem", "privateKey": "k.pem""#, "", "signIn", "needs HTTPS"),
    ] as [(String, String, String, String)])
    func mistakes(old: String, new: String, path: String, message: String) {
        let check = checkPeople((old, new))
        #expect(check.configuration == nil)
        let errors = check.problems.filter { $0.severity == .error }
        #expect(errors.contains { $0.path == path && $0.message.contains(message) }, "\(errors)")
    }

    @Test func peopleAndSignInBelongTogether() {
        let signIn = #""signIn": {"address": "https://mail.example.com:8443", "providers": {\#(provider)}},"#
        let without = checkPeople((signIn, ""))
        #expect(without.configuration == nil && without.problems.contains { $0.message.contains("\"signIn\" is missing") })

        // An account can't belong to somebody in a file without people.
        let noPeople = checkPeople((#""people": {"Ann""#, #""x": {"Ann""#))
        #expect(noPeople.problems.contains { $0.message.contains("the file has no \"people\"") })
    }

    /// The owner starts without knowing their own subject.
    @Test func signingInCanComeFirst() throws {
        let text = """
            {"version": 1, "dataFolder": "/d", "groups": {}, "accounts": {}, "roles": {}, "agents": {},
             "listen": {"address": "127.0.0.1", "port": 8443, "names": ["mail.example.com"], "certificate": "c.pem", "privateKey": "k.pem"},
             "signIn": {"address": "\(address)", "providers": {\(provider)}}}
            """
        let check = checkConfiguration(Array(text.utf8))
        #expect(check.configuration?.signIn != nil)
        #expect(check.problems.contains { $0.severity == .warning && $0.message.contains("Sign in once at \(address)/mail/people") })
    }

    /// Neither they nor their agents get in, and the file is still right.
    @Test func somebodyShutOutHasNoTokens() throws {
        let configuration = try #require(checkPeople((bo, bo + #", "revoked": true"#)).configuration)
        #expect(configuration.people.map(\.isRevoked) == [false, true])
        #expect(configuration.agents.map { $0.tokens.map(\.agent.tokenID) } == [["h1"], []])
        #expect(configuration.agents.map(\.revokedTokens) == [[], ["m1"]])
    }

    @Test func anAddressIsNoSubject() {
        let check = checkPeople(("bo-2", "bo@example.org"))
        #expect(check.configuration != nil)
        #expect(check.problems.contains { $0.severity == .warning && $0.path == "people.Bo.subject" && $0.message.contains("email address") })
    }

    /// Swift takes these two texts as equal.
    @Test func peopleAreComparedByteForByte() {
        let (plain, kelvin) = ("K", "\u{212A}")
        #expect(plain == kelvin)
        let ids = [
            PersonID(issuer: "https://id.example.com", subject: plain), PersonID(issuer: "https://id.example.com", subject: kelvin),
            PersonID(issuer: "https://id.example.com/" + kelvin, subject: plain), PersonID(issuer: "https://id.example.com/K", subject: plain),
        ]
        #expect(Set(ids).count == 4 && ids[0] != ids[1] && ids[2] != ids[3])
        #expect(ids[0] == PersonID(issuer: "https://id.example.com", subject: "K"))
    }

    @Test func theReportExplainsPeopleAndProviders() throws {
        let text = CheckReport(checkPeople(), clientSecrets: .states([.missing])).text
        for part in [
            "  Every request needs the token of an agent, except for the pages where people sign in.\n",
            """
            Signing in
              People open https://mail.example.com:8443/mail/people in a browser. Who isn't in "people" gets nowhere.
              Provider "home", "https://id.example.com", where PhotonMail is the client "photonmail".
                Register this address there: https://mail.example.com:8443/mail/people/sign-in/home/callback
                No client secret is stored for it. If the provider gave you one, store it with photonmail set-client-secret home.
                This check can't tell whether it proves a fresh sign-in
            """,
            "Account \"work\"\n  Belongs to \"Ann\". Nobody else sees its messages or can approve them.\n",
            """
            Person "Ann"
              Is who "https://id.example.com" calls "ann-1".
              Has the account "work", and approves the messages from there.
              Owns this server, so only they can turn sending on again after it was stopped. They can't see or approve the messages of others.
            """,
            "approved by the person whose account it is",
        ] {
            #expect(text.contains(part), "\(part)\n---\n\(text)")
        }
        // The four are about the roles, which may write to anyone.
        #expect(text.hasSuffix("\n0 errors, 4 warnings.\n"))
    }

    @Test(arguments: [("https://appleid.apple.com", "It can't be used to approve"), ("https://accounts.google.com", "It probably can't be used to approve")])
    func providersThatCannotProveAFreshSignIn(issuer: String, words: String) {
        let text = CheckReport(checkConfiguration(Array(peopleText.replacingOccurrences(of: "https://id.example.com", with: issuer).utf8))).text
        #expect(text.contains("    warning: " + words) && text.hasSuffix("\n0 errors, 5 warnings.\n"), "\(text)")
    }
}
