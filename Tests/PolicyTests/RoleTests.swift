import MailCore
import Policy
import Testing

@Suite struct RoleTests {
    @Test func anActionWithoutItsLimitsIsRefused() {
        #expect(throws: RoleError.sendNeedsLimits) {
            try Role(name: "r", account: work, actions: [.send], folders: .any, people: .anyone, age: .any, sending: nil)
        }
        #expect(throws: RoleError.limitsWithoutSend) {
            try Role(name: "r", account: work, actions: [.draft], folders: .any, people: .anyone, age: .any, sending: openSending)
        }
    }

    @Test func skippingApprovalNeedsAFixedList() throws {
        func make(_ recipients: SendLimits.Recipients) throws(RoleError) -> SendLimits {
            try SendLimits(recipients: recipients, repliesOnly: true, approval: .never)
        }
        let ann = try AddressRule.address("ann@example.com")
        let domain = try AddressRule.domain("example.com")
        #expect(throws: RoleError.approvalNeedsFixedRecipients) { try make(.anyone) }
        #expect(throws: RoleError.approvalNeedsFixedRecipients) { try make(.only([])) }
        #expect(throws: RoleError.approvalNeedsFixedRecipients) { try make(.only([domain])) }
        #expect(throws: RoleError.approvalNeedsFixedRecipients) { try make(.only([ann, domain])) }
        #expect(try make(.only([ann])).approval == .never)
    }

    @Test(arguments: [0, -1, 501, Int.max, Int.min]) func numbersOutOfRange(_ number: Int) {
        #expect(throws: RoleError.outOfRange(.recipientsPerMessage, limit: 500)) {
            try SendLimits(recipients: .anyone, repliesOnly: false, approval: .always, recipientsPerMessage: number)
        }
        #expect(throws: RoleError.outOfRange(.recipientsPerHour, limit: 500)) {
            try SendLimits(recipients: .anyone, repliesOnly: false, approval: .always, recipientsPerHour: number)
        }
        #expect(throws: RoleError.outOfRange(.recipientsPerDay, limit: 500)) {
            try SendLimits(recipients: .anyone, repliesOnly: false, approval: .always, recipientsPerDay: number)
        }
    }

    @Test func numbersAreCarried() throws {
        let plain = try SendLimits(recipients: .anyone, repliesOnly: false, approval: .always)
        #expect([plain.recipientsPerMessage, plain.recipientsPerHour, plain.recipientsPerDay] == [10, 20, 50])
        let set = try SendLimits(
            recipients: .anyone, repliesOnly: false, approval: .always, recipientsPerMessage: 1,
            recipientsPerHour: 2, recipientsPerDay: 500)
        #expect([set.recipientsPerMessage, set.recipientsPerHour, set.recipientsPerDay] == [1, 2, 500])
    }

    @Test(arguments: [0, -1, Role.ageLimit + 1, .min, .max]) func ageOutOfRange(_ seconds: Int64) {
        #expect(throws: RoleError.ageOutOfRange(limit: Role.ageLimit)) { try role(age: .atMost(seconds: seconds)) }
    }

    @Test func names() throws {
        #expect(throws: RoleError.empty(.account)) { try AccountName("") }
        #expect(throws: RoleError.empty(.folder)) { try FolderName("") }
        #expect(throws: RoleError.empty(.group)) { try PeopleGroup(name: "", members: []) }
        #expect(throws: RoleError.empty(.role)) {
            try Role(name: "", account: work, actions: [], folders: .any, people: .anyone, age: .any, sending: nil)
        }
        for text in ["a\0", "a\nb", "a\r\nb", "\u{1B}[2J", "a\u{7F}"] {
            #expect(throws: RoleError.controlCharacter(.account)) { try AccountName(text) }
            #expect(throws: RoleError.controlCharacter(.folder)) { try FolderName(text) }
        }
        #expect(throws: RoleError.tooLong(.account, limit: 128)) { try AccountName(String(repeating: "a", count: 129)) }
        #expect(throws: RoleError.tooLong(.folder, limit: 1024)) { try FolderName(String(repeating: "a", count: 1025)) }
        #expect(throws: RoleError.tooLong(.group, limit: 128)) {
            try PeopleGroup(name: String(repeating: "é", count: 65), members: [])
        }
        #expect(try FolderName(String(repeating: "a", count: 1024)).description.count == 1024)
        #expect(try AccountName("work") != AccountName("Work"))
    }

    @Test func folderNamesAreExact() throws {
        #expect(try FolderName("inbox") == FolderName("INBOX"))
        #expect(try FolderName("InBox").description == "INBOX")
        for (a, b) in [
            ("Support", "support"), ("Support", "Support "), ("Support", "Support/Old"), ("INBOX/a", "inbox/a"),
            ("INBOX", "INBOXES"), ("caf\u{E9}", "cafe\u{301}"), ("INBOX", "\u{131}NBOX"),
        ] {
            #expect(try FolderName(a) != FolderName(b), "\(a) \(b)")
        }
    }

    @Test func listsHaveLimits() throws {
        let ann = try AddressRule.address("ann@example.com")
        #expect(throws: RoleError.tooMany(.groupMembers, limit: 1000)) { try group(Array(repeating: ann, count: 1001)) }
        #expect(throws: RoleError.tooMany(.recipients, limit: 1000)) {
            try SendLimits(recipients: .only(Array(repeating: ann, count: 1001)), repliesOnly: false, approval: .always)
        }
        let one = try group([ann])
        #expect(throws: RoleError.tooMany(.groups, limit: 100)) {
            try role(people: .only(Array(repeating: one, count: 101)))
        }
        let folders = Set(try (0...1000).map { try FolderName("f\($0)") })
        #expect(throws: RoleError.tooMany(.folders, limit: 1000)) { try role(folders: .only(folders)) }
    }

    @Test(arguments: [
        "", "ann", "@example.com", "ann@", "ann@example.com ", "Ann <ann@example.com>", "<ann@example.com>",
        "ann@example.com, bob@example.com", "ann@example.com.", "ann@.example.com", "a@b@example.com", "*@example.com ",
        "ann(x)@example.com", "ann@example.com\n", "ann@exa\u{200B}mple.com", "\"a b\"@example.com", "ann@*.example.com",
        String(repeating: "a", count: 100_000) + "@example.com",
    ])
    func malformedAddresses(_ text: String) {
        #expect(throws: RoleError.malformedAddress) { try AddressRule.address(text) }
    }

    @Test(arguments: [
        "", ".", "example.com.", ".example.com", "example..com", "*.example.com", "*", "ann@example.com", "@example.com",
        "example.com, example.org", " example.com", "example.com>", "exa mple.com", "example.com\0", "exam\u{202E}ple.com",
    ])
    func malformedDomains(_ text: String) {
        #expect(throws: RoleError.malformedDomain) { try AddressRule.domain(text) }
        #expect(throws: RoleError.malformedDomain) { try AddressRule.domain(text, includingSubdomains: true) }
    }

    @Test(arguments: ["com", "localhost", "[192.0.2.1]"]) func domainsTooWideForSubdomains(_ text: String) throws {
        #expect(throws: RoleError.domainTooWide) { try AddressRule.domain(text, includingSubdomains: true) }
        _ = try AddressRule.domain(text)
    }
}
