import MailCore
import Policy
import Testing

@Suite struct SendDecisionTests {
    static func request(
        to: [String] = [], cc: [String] = [], bcc: [String] = [], _ composition: Composition = .new,
        account: AccountName = work
    ) -> SendRequest {
        SendRequest(account: account, to: mailboxes(to), cc: mailboxes(cc), bcc: mailboxes(bcc), composition: composition)
    }

    static func sender(
        _ recipients: SendLimits.Recipients = .anyone, repliesOnly: Bool = false,
        approval: SendLimits.Approval = .always, perMessage: Int = 10
    ) throws -> Role {
        try role([.send], sending: SendLimits(
            recipients: recipients, repliesOnly: repliesOnly, approval: approval, recipientsPerMessage: perMessage))
    }

    @Test func grantedAndRefused() throws {
        let request = Self.request(to: ["ann@example.com"])
        #expect(try Self.sender().decide(request, now: now) == .allowed(.always))
        let others = try role(Set(Action.allCases).subtracting([.send]))
        #expect(others.decide(request, now: now) == .refused(.actionNotGranted(.send)))
        let home = Self.request(to: ["ann@example.com"], account: try AccountName("home"))
        #expect(try Self.sender().decide(home, now: now) == .refused(.otherAccount))
    }

    @Test func recipientsInEveryFieldAreChecked() throws {
        let role = try Self.sender(.only([.address("ann@example.com"), .domain("example.org")]))
        let ok = "ann@example.com", bad = "eve@evil.example"
        #expect(role.decide(Self.request(to: [ok], cc: ["b@example.org"], bcc: ["c@example.org"]), now: now) == .allowed(.always))
        #expect(role.decide(Self.request(to: [bad]), now: now) == .refused(.recipientNotAllowed(position: 0)))
        #expect(role.decide(Self.request(to: [ok], cc: [bad]), now: now) == .refused(.recipientNotAllowed(position: 1)))
        #expect(role.decide(Self.request(to: [ok], cc: [ok], bcc: [ok, bad]), now: now) == .refused(.recipientNotAllowed(position: 3)))
        #expect(try Self.sender(.only([])).decide(Self.request(to: [ok]), now: now) == .refused(.recipientNotAllowed(position: 0)))
    }

    @Test func recipientsPerMessage() throws {
        let role = try Self.sender(perMessage: 3)
        #expect(role.decide(Self.request(), now: now) == .refused(.noRecipients))
        #expect(role.decide(Self.request(to: ["a@example.com"], cc: ["b@example.com"], bcc: ["c@example.com"]), now: now) == .allowed(.always))
        let four = Self.request(to: ["a@example.com"], cc: ["b@example.com"], bcc: ["c@example.com", "d@example.com"])
        #expect(role.decide(four, now: now) == .refused(.tooManyRecipients(limit: 3)))
        // The same address again still counts.
        let same = Self.request(bcc: Array(repeating: "a@example.com", count: 100_000))
        #expect(role.decide(same, now: now) == .refused(.tooManyRecipients(limit: 3)))
    }

    @Test func withoutApproval() throws {
        let role = try Self.sender(.only([.address("ann@example.com")]), approval: .never)
        #expect(role.decide(Self.request(to: ["ann@example.com"]), now: now) == .allowed(.never))
        #expect(role.decide(Self.request(to: ["ann@example.com"], bcc: ["bob@example.com"]), now: now)
            == .refused(.recipientNotAllowed(position: 1)))
    }

    @Test func repliesOnly() throws {
        let role = try Self.sender(repliesOnly: true)
        let original = message(from: "ann@example.com", to: "help@example.org", cc: "bob@example.com")
        let reply = Composition.reply(to: original, replyTo: field("list@example.net"))
        #expect(role.decide(Self.request(to: ["ann@example.com"]), now: now) == .refused(.notAReply))
        #expect(role.decide(Self.request(to: ["ann@example.com"], .reply(to: nil, replyTo: noField)), now: now) == .refused(.notFound))
        for address in ["Ann@example.com", "help@example.org", "bob@example.com", "list@example.net"] {
            #expect(role.decide(Self.request(to: [address], reply), now: now) == .allowed(.always))
        }
        // Somebody new, or from the same domain, isn't in the thread.
        for address in ["eve@evil.example", "carol@example.com", "ann@mail.example.com"] {
            #expect(role.decide(Self.request(to: ["ann@example.com"], bcc: [address], reply), now: now)
                == .refused(.recipientNotInThread(position: 1)))
        }
        // Nobody in a field with doubts is in the thread.
        let doubtful = Composition.reply(to: message(from: "ann@example.com, <"), replyTo: field("ann@example.com x"))
        #expect(role.decide(Self.request(to: ["ann@example.com"], doubtful), now: now) == .refused(.recipientNotInThread(position: 0)))
    }

    @Test func repliesByRolesThatMayWriteToOthers() throws {
        let role = try Self.sender()
        let request = Self.request(to: ["new@example.com"], .reply(to: message(), replyTo: noField))
        #expect(role.decide(request, now: now) == .allowed(.always))
        #expect(role.decide(Self.request(to: ["new@example.com"], .reply(to: nil, replyTo: noField)), now: now) == .refused(.notFound))
    }

    @Test func everyLimitTogether() throws {
        let limits = try SendLimits(
            recipients: .only([.address("ann@example.com"), .address("bob@example.com")]), repliesOnly: true,
            approval: .never, recipientsPerMessage: 1)
        let role = try role(
            [.headers, .send], folders: .only([support]), people: .only([group([.address("ann@example.com")])]),
            age: .atMost(seconds: day), sending: limits)
        func decide(_ to: [String], _ message: MessageFacts) -> SendDecision {
            role.decide(Self.request(to: to, .reply(to: message, replyTo: noField)), now: now)
        }
        #expect(decide(["ann@example.com"], message()) == .allowed(.never))
        #expect(decide(["bob@example.com"], message()) == .refused(.recipientNotInThread(position: 0)))
        #expect(decide(["help@example.org"], message()) == .refused(.recipientNotAllowed(position: 0)))
        #expect(decide(["ann@example.com", "bob@example.com"], message()) == .refused(.tooManyRecipients(limit: 1)))
        #expect(decide(["ann@example.com"], message(received: nil)) == .refused(.dateUnknown))
        #expect(decide(["ann@example.com"], message(folder: try! FolderName("Private"))) == .refused(.folderNotAllowed))
        #expect(role.decide(.read, on: message(), now: now) == .refused(.actionNotGranted(.read)))
    }

    /// Every reason has an answer, and those about hidden mail all give the same one.
    @Test func answers() {
        let hidden: [Refusal] = [
            .otherAccount, .notFound, .folderNotAllowed, .peopleNotAllowed, .peopleUncertain, .tooOld, .dateUnknown,
            .dateInFuture, .destinationNotAllowed, .destinationUnknown,
        ]
        for reason in hidden { #expect(reason.answer == .notFound) }
        #expect(Refusal.actionNotGranted(.read).answer == .actionNotGranted(.read))
        #expect(Refusal.noRecipients.answer == .noRecipients)
        #expect(Refusal.tooManyRecipients(limit: 3).answer == .tooManyRecipients(limit: 3))
        #expect(Refusal.recipientNotAllowed(position: 1).answer == .recipientNotAllowed(position: 1))
        #expect(Refusal.notAReply.answer == .notAReply)
        #expect(Refusal.recipientNotInThread(position: 2).answer == .recipientNotInThread(position: 2))
    }
}
