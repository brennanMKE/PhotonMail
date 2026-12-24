import MailCore
import Policy
import Testing

@Suite struct PeopleTests {
    static func decide(_ rules: [AddressRule], _ message: MessageFacts) throws -> Decision {
        try role(people: .only([group(rules)])).decide(.read, on: message, now: now)
    }

    static func matches(_ rule: AddressRule, _ address: String) throws -> Bool {
        let decision = try decide([rule], message(from: address, to: "other@other.example"))
        // The same rule means the same for recipients.
        let limits = try SendLimits(recipients: .only([rule]), repliesOnly: false, approval: .always)
        let request = SendRequest(account: work, to: mailboxes([address]), cc: [], bcc: [], composition: .new)
        let sending = try role(sending: limits).decide(request, now: now)
        #expect((decision == .allowed) == (sending == .allowed(.always)))
        return decision == .allowed
    }

    @Test func addresses() throws {
        let ann = try AddressRule.address("Ann.Lee@Example.com")
        for address in ["ann.lee@example.com", "ANN.LEE@EXAMPLE.COM"] { #expect(try Self.matches(ann, address)) }
        for address in [
            "annlee@example.com", "xann.lee@example.com", "ann.lee+x@example.com", "ann.lee@example.org",
            "ann.lee@example.com.evil.org", "ann.lee@mail.example.com", "ann.lee@notexample.com", "ann.lee@example.co",
            "\u{430}nn.lee@example.com",
        ] {
            #expect(try !Self.matches(ann, address), "\(address)")
        }
    }

    @Test func domains() throws {
        let exact = try AddressRule.domain("Example.com")
        let below = try AddressRule.domain("example.com", includingSubdomains: true)
        for address in ["ann@example.com", "BOB@EXAMPLE.COM"] {
            #expect(try Self.matches(exact, address))
            #expect(try Self.matches(below, address))
        }
        for address in ["ann@mail.example.com", "ann@a.b.C.EXAMPLE.com"] {
            #expect(try !Self.matches(exact, address))
            #expect(try Self.matches(below, address))
        }
        for address in [
            "ann@notexample.com", "ann@example.com.evil.org", "ann@mail.notexample.com", "ann@com", "ann@example",
            "example.com@evil.org", "ann@example.org", "ann@example-com", "ann@xample.com",
        ] {
            #expect(try !Self.matches(exact, address), "\(address)")
            #expect(try !Self.matches(below, address), "\(address)")
        }
    }

    @Test func nonASCIIDomainsAreExactBytes() throws {
        let rule = try AddressRule.domain("b\u{FC}cher.example", includingSubdomains: true)
        #expect(try Self.matches(rule, "ann@B\u{FC}CHER.example"))
        #expect(try Self.matches(rule, "ann@mail.b\u{FC}cher.example"))
        for domain in ["xn--bcher-kva.example", "bu\u{308}cher.example", "b\u{DC}cher.example", "bucher.example"] {
            #expect(try !Self.matches(rule, "ann@\(domain)"), "\(domain)")
        }
        // Cyrillic letters that look the same.
        #expect(try !Self.matches(.domain("example.com"), "ann@ex\u{430}mple.com"))
    }

    @Test func anyOfFromToAndCc() throws {
        let ann = try AddressRule.address("ann@example.com")
        let other = "x@other.example"
        #expect(try Self.decide([ann], message(from: "ann@example.com", to: other, cc: other)) == .allowed)
        #expect(try Self.decide([ann], message(from: other, to: "\(other), Ann <ann@example.com>")) == .allowed)
        #expect(try Self.decide([ann], message(from: other, to: other, cc: "team: ann@example.com;")) == .allowed)
        #expect(try Self.decide([ann], message(from: other, to: other, cc: other)) == .refused(.peopleNotAllowed))
        // A name isn't an address.
        #expect(try Self.decide([ann], message(from: "\"ann@example.com\" <\(other)>", to: other)) == .refused(.peopleNotAllowed))
    }

    @Test func emptyListsAllowNobody() throws {
        #expect(try role(people: .only([])).decide(.read, on: message(), now: now) == .refused(.peopleNotAllowed))
        #expect(try Self.decide([], message()) == .refused(.peopleNotAllowed))
        #expect(try role(people: .anyone).decide(.read, on: message(from: "<"), now: now) == .allowed)
    }

    @Test func membersOfEveryGroupMatch() throws {
        let role = try role(people: .only([group([.address("ann@example.com")]), group([.domain("example.org")])]))
        #expect(role.decide(.read, on: message(from: "ann@example.com", to: "x@x.example"), now: now) == .allowed)
        #expect(role.decide(.read, on: message(from: "x@example.org", to: "x@x.example"), now: now) == .allowed)
        #expect(role.decide(.read, on: message(from: "bob@example.com", to: "x@x.example"), now: now) != .allowed)
    }

    /// Each has `ann@example.com` in it, and something that other software may read differently.
    @Test(arguments: [
        "ann@example.com <eve@evil.example>", "ann@example.com, eve", "ann @example.com", "<@evil.example:ann@example.com>",
        "ann@example.com, \"eve@evil.example\"@example.org", "ann@example.com, \"open", "ann@example.com\u{1}",
        "ann(x)@example.com",
    ])
    func doubtsNeverMatch(_ text: String) throws {
        #expect(!list(text).doubts.isEmpty)
        let rule = try AddressRule.domain("example.com", includingSubdomains: true)
        let other = "x@other.example"
        #expect(try Self.decide([rule], message(from: text, to: other)) == .refused(.peopleUncertain))
        #expect(try Self.decide([rule], message(from: other, to: text)) == .refused(.peopleUncertain))
        #expect(try Self.decide([rule], message(from: other, to: other, cc: text)) == .refused(.peopleUncertain))
        // Another field that is certain still counts.
        #expect(try Self.decide([rule], message(from: "ann@example.com", to: text)) == .allowed)
    }

    @Test func fieldsThatAreNotCertain() throws {
        #expect(AddressField([]).addresses == [])
        #expect(AddressField([list("ann@example.com")]).addresses?.count == 1)
        // Two fields with the same name.
        #expect(AddressField([list("ann@example.com"), list("ann@example.com")]) == .unreadable)
        let many = Array(repeating: "ann@example.com", count: 1001).joined(separator: ",")
        #expect(field(many) == .unreadable)
        let long = list(many, limits: .init(mailboxes: 2000))
        #expect(long.doubts.isEmpty && AddressField([long]) == .unreadable)
        var facts = message(to: "x@other.example")
        facts.from = .unreadable
        #expect(try Self.decide([.domain("example.com")], facts) == .refused(.peopleUncertain))
    }
}
