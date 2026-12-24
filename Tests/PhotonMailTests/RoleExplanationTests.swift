import Foundation
import HTTPCore
import MailCore
import Policy
import Testing
@testable import PhotonMail

private let now: Int64 = 1_800_000_000
private let workAccount = try! AccountName("work")
private let support = try! FolderName("Support")
private let ann = "ann@example.com"

private func field(_ text: String) -> AddressField {
    AddressField([ByteBuffer(bytes: text.utf8).withReadableSpan { AddressList(parsing: $0) }])
}

private func limits(
    _ recipients: SendLimits.Recipients = .anyone, repliesOnly: Bool = false, approval: SendLimits.Approval = .always
) throws -> SendLimits {
    try SendLimits(recipients: recipients, repliesOnly: repliesOnly, approval: approval)
}

private func role(
    _ actions: Set<Action>, folders: Role.Folders = .only([support]), people: Role.People = .anyone,
    age: Role.Age = .atMost(seconds: 86400), sending: SendLimits? = nil
) throws -> Role {
    try Role(
        name: "test", account: workAccount, actions: actions, folders: folders, people: people, age: age,
        sending: actions.contains(.send) ? try sending ?? limits() : nil)
}

private func group(_ members: AddressRule...) throws -> Role.People { .only([try PeopleGroup(name: "Boats", members: members)]) }

/// What Policy decides for a message and a recipient that suit the role as well as any could.
private func decides(_ ability: RoleExplanation.Ability, _ role: Role) throws -> Bool {
    let message = MessageFacts(
        account: workAccount, folder: support, from: field(ann), to: field("bo@example.com"), cc: AddressField([]), received: now)
    func isAllowed(_ request: MessageRequest) -> Bool { role.decide(request, on: message, now: now) == .allowed }
    switch ability {
    case .headers:
        let sees = isAllowed(.headers)
        // Without mail to find, a search may be allowed but finds nothing.
        #expect(!sees || role.decideSearch(of: [.from, .subject, .date], in: support, account: workAccount) == .allowed)
        return sees
    case .searchText:
        return isAllowed(.headers) && role.decideSearch(of: [.wholeBody], in: support, account: workAccount) == .allowed
    case .read: return isAllowed(.read)
    case .attachments: return isAllowed(.attachments)
    case .label: return isAllowed(.label)
    case .move: return isAllowed(.move(to: support, kind: .ordinary))
    case .trash: return isAllowed(.trash)
    case .draft: return role.decideDraft(.new, in: workAccount, now: now) == .allowed
    case .send:
        let to = [try OutgoingMailbox(address: ann)]
        let compositions: [Composition] = [.new, .reply(to: message, replyTo: AddressField([]))]
        return compositions.contains { composition in
            let request = SendRequest(account: workAccount, to: to, cc: [], bcc: [], composition: composition)
            return role.decide(request, now: now) == .allowed(role.sending?.approval ?? .always)
        }
    }
}

@Suite(.timeLimit(.minutes(1))) struct RoleExplanationTests {
    /// Every set of actions, with every kind of limit: the words say what the decisions do.
    @Test func wordsMatchDecisions() throws {
        let sendings = [
            try limits(), try limits(repliesOnly: true), try limits(.only([])),
            try limits(.only([.address(ann)]), approval: .never), try limits(.only([.domain("example.com")]), repliesOnly: true),
        ]
        let peoples: [Role.People] = [.anyone, try group(.address(ann)), try group(), .only([])]
        for bits in 0..<1 << Action.allCases.count {
            let actions = Set(Action.allCases.enumerated().filter { bits & 1 << $0.offset != 0 }.map(\.element))
            for folders in [.any, .only([support]), .only([])] as [Role.Folders] {
                for people in peoples {
                    for sending in actions.contains(.send) ? sendings : [sendings[0]] {
                        let role = try role(actions, folders: folders, people: people, sending: sending)
                        let explanation = RoleExplanation(role)
                        let expected = try RoleExplanation.Ability.allCases.filter { try decides($0, role) }
                        #expect(explanation.can == expected, "\(role)")
                        #expect(Set(explanation.can + explanation.cannot) == Set(RoleExplanation.Ability.allCases))
                        #expect(explanation.can.count + explanation.cannot.count == RoleExplanation.Ability.allCases.count)
                    }
                }
            }
        }
    }

    /// Every action is an ability, and each has words of its own.
    @Test func everyActionHasWords() throws {
        for action in Action.allCases {
            let ability = try #require(RoleExplanation.Ability.allCases.first { "\($0)" == action.rawValue })
            #expect(RoleExplanation(try role([action])).can == [ability])
        }
        for isAllowed in [true, false] {
            let words = RoleExplanation.Ability.allCases.map { $0.words(isAllowed) }
            #expect(Set(words).count == words.count)
        }
    }

    @Test func risks() throws {
        func risks(
            _ actions: Set<Action>, folders: Role.Folders = .any, people: Role.People = .anyone,
            age: Role.Age = .atMost(seconds: 60), sending: SendLimits? = nil
        ) throws -> [RoleExplanation.Risk] {
            RoleExplanation(try role(actions, folders: folders, people: people, age: age, sending: sending)).risks
        }
        #expect(try risks([.headers]) == [])
        #expect(try risks([.headers], age: .any) == [.seesAllMail])
        #expect(try risks([.headers], folders: .only([support]), age: .any) == [])
        #expect(try risks([.headers], people: group(.domain("example.com")), age: .any) == [])
        #expect(try risks([.headers, .read]) == [])
        #expect(try risks([.headers, .read, .attachments]) == [.searchesText])
        #expect(try risks([.send]) == [.sendsToAnyone(repliesOnly: false)])
        #expect(try risks([.send], sending: limits(repliesOnly: true)) == [.sendsToAnyone(repliesOnly: true)])
        #expect(try risks([.send], sending: limits(.only([.address(ann)]))) == [])
        #expect(try risks([.send], sending: limits(.only([.address(ann)]), approval: .never)) == [.sendsWithoutApproval])
        #expect(try risks([.attachments, .send], sending: limits(.only([.address(ann)]))) == [.attachmentsAndSending])
        let domains: [AddressRule] = [
            try .domain("example.com"), try .domain("Gmail.com"), try .domain("co.uk", includingSubdomains: true), try .domain("co.uk"),
        ]
        #expect(try risks([.send], sending: limits(.only(domains))) == [
            .sendsToDomain("example.com"), .publicProvider("gmail.com"), .sharedEnding("co.uk"), .sendsToDomain("co.uk"),
        ])
        #expect(try risks([.headers], people: .only([PeopleGroup(name: "x", members: domains)])) == [
            .publicProvider("gmail.com"), .sharedEnding("co.uk"),
        ])
        #expect(try risks([.headers], folders: .only([])) == [.seesNoMail])
        #expect(try risks([.send], folders: .only([]), sending: limits(.only([.address(ann)]), repliesOnly: true)) == [.seesNoMail])
        #expect(try risks([.send], sending: limits(.only([]))) == [.sendsToNobody])
        #expect(try risks([.move], folders: .only([support])) == [.nowhereToMove])
    }

    @Test func reportOfTheExample() throws {
        let report = CheckReport(checkConfiguration(Array(try exampleConfiguration().utf8)))
        #expect(report.isUsable)
        #expect(report.text.contains("""
            Role "support" for the account "work"
              Can:
                - list and search mail, and see who it is from and to, its subject and its date
                - read the text of mail
                - save drafts
                - send mail
              Can't:
                - search the text of mail
                - see or open attachments
                - change flags or labels
                - move mail to another folder
                - move mail to Trash
              Limits:
                - Only mail in the folder "Support", from and to anyone, received in the last 90 days.
                - You approve each message before it is sent.

            """))
        #expect(report.text.contains("""
            Agent "backup-monitor"
              Has the role "notifier" for the account "work".
              Can't use the account "private".
            """))
        #expect(report.text.contains("""
            PhotonMail's own files
              Belong in the folder "/var/lib/photonmail", such as the passwords, the audit log and the count of recipients.
              This check changes nothing there, and never shows a password.

            Sending
              All accounts together can send to at most 500 recipients in a day. Nothing in the file can change that.
              Every recipient counts, also if the message then can't be sent.
              A day is the last 24 hours, not a date. Time while this machine is off doesn't count, so the limits may last longer.
              A message over a limit is refused. It doesn't wait for a better time, and too many of them stop all sending.
              This version of PhotonMail has no way to approve a message yet, so only roles that need no approval can send.
              A message that needs your approval waits at most 24 hours for it, and is dropped then.
              After your approval it is sent within 15 minutes, or dropped.
              A restart drops all messages that wait.

            """))
        #expect(report.text.contains("  All agents together can send to at most 25 recipients in a day for this account.\n"))
        #expect(report.text.hasSuffix("\n0 errors, 2 warnings.\n"))
    }

    /// Without a role that may send the folder isn't required, but no account can be connected without it.
    @Test func aMissingFolderIsPointedOut() {
        let text = """
            {"version": 1, "groups": {}, "agents": {}, "roles": {}, "accounts": {"work": {"address": "me@example.com", "user": "me",
             "imap": {"server": "imap.example.com", "port": 993}, "smtp": {"server": "smtp.example.com", "port": 465}}}}
            """
        let report = CheckReport(checkConfiguration(Array(text.utf8)))
        #expect(report.isUsable && report.text.contains("The file has no \"dataFolder\". PhotonMail needs one before it can connect accounts"))
    }

    /// The file is right, but PhotonMail can't use its folder.
    @Test func aFolderThatCannotBeUsedIsAnError() throws {
        let check = checkConfiguration(Array(try exampleConfiguration().utf8))
        let report = CheckReport(check, folderProblem: .openToOthers)
        #expect(!report.isUsable && report.text.contains("\n  error: other users have access to the folder; try chmod 700"))
        #expect(report.text.hasSuffix("\n1 error, 2 warnings. PhotonMail can't use this file.\n"))
    }

    /// Attachments with one role and sending with another give the same risk as one role with both.
    @Test func attachmentsAndSendingAcrossRoles() throws {
        let example = try exampleConfiguration()
        #expect(!CheckReport(checkConfiguration(Array(example.utf8))).text.contains("with another"))
        let text = example.replacingOccurrences(of: #"["headers", "label"]"#, with: #"["headers", "attachments"]"#)
        let report = CheckReport(checkConfiguration(Array(text.utf8)))
        #expect(report.isUsable && report.text.contains("open attachments with one role and send mail with another"))
    }

    /// A name can't pretend to be other lines of the report or change how they are shown.
    @Test func hiddenCharactersAreShown() throws {
        let text = try exampleConfiguration()
            .replacingOccurrences(of: "\"Support\"", with: #""a\u202eb\u200b\u00a0""#)
            .replacingOccurrences(of: "\"cleo\"", with: "\"cl\u{2066}eo\"")
        let report = CheckReport(checkConfiguration(Array(text.utf8)))
        #expect(report.isUsable)
        #expect(report.text.contains(#"the folder "a\u202eb\u200b\u00a0","#) && report.text.contains(#"logs in as "cl\u2066eo"."#))

        let wrong = CheckReport(checkConfiguration(Array(#"{"version": 1, "\u001b[2J\u202e": 1}"#.utf8)))
        #expect(!wrong.isUsable && wrong.text.contains(#"column 16, "\u001b[2J\u202e": there is no such key"#))
    }

    @Test func manyProblemsAreCounted() {
        let keys = (0..<60).map { "\"k\($0)\": 1" }.joined(separator: ", ")
        let report = CheckReport(checkConfiguration(Array("{\(keys)}".utf8)))
        #expect(report.text.contains("  and 15 more\n") && report.text.contains("\n65 errors, 0 warnings. PhotonMail can't use this file.\n"))
    }
}
