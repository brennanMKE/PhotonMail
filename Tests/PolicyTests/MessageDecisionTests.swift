import MailCore
import Policy
import Testing

@Suite struct MessageDecisionTests {
    static let requests: [MessageRequest] = [
        .headers, .read, .attachments, .label, .move(to: support, kind: .ordinary), .trash,
    ]

    // MARK: Actions

    @Test(arguments: requests) func eachActionGrantedAlone(_ request: MessageRequest) throws {
        let role = try role([request.action])
        #expect(role.decide(request, on: message(), now: now) == .allowed)
        for other in Self.requests where other != request {
            #expect(role.decide(other, on: message(), now: now) == .refused(.actionNotGranted(other.action)))
        }
    }

    @Test(arguments: requests) func eachActionRefusedAlone(_ request: MessageRequest) throws {
        let role = try role(Set(Action.allCases).subtracting([request.action]))
        #expect(role.decide(request, on: message(), now: now) == .refused(.actionNotGranted(request.action)))
        for other in Self.requests where other != request {
            #expect(role.decide(other, on: message(), now: now) == .allowed)
        }
    }

    @Test func aRoleWithoutActionsDoesNothing() throws {
        let role = try role([])
        for request in Self.requests { #expect(role.decide(request, on: message(), now: now) != .allowed) }
        #expect(role.decideSearch(of: [], in: support, account: work) != .allowed)
        #expect(role.decideDraft(.new, in: work, now: now) != .allowed)
        #expect(role.visibleFolders([support], in: work).isEmpty)
        #expect(role.visible([message()], now: now, facts: { $0 }).isEmpty)
    }

    @Test func drafts() throws {
        let drafter = try role([.draft], folders: .only([support]))
        #expect(drafter.decideDraft(.new, in: work, now: now) == .allowed)
        #expect(drafter.decideDraft(.reply(to: message(), replyTo: noField), in: work, now: now) == .allowed)
        #expect(drafter.decideDraft(.reply(to: nil, replyTo: noField), in: work, now: now) == .refused(.notFound))
        let hidden = message(folder: try FolderName("Private"))
        #expect(drafter.decideDraft(.reply(to: hidden, replyTo: noField), in: work, now: now) == .refused(.folderNotAllowed))
        #expect(drafter.decideDraft(.new, in: try AccountName("home"), now: now) == .refused(.otherAccount))
        let others = try role(Set(Action.allCases).subtracting([.draft]))
        #expect(others.decideDraft(.new, in: work, now: now) == .refused(.actionNotGranted(.draft)))
    }

    // MARK: Moving

    @Test func moving() throws {
        let done = try FolderName("Done"), bin = try FolderName("Bin"), secret = try FolderName("Secret")
        let mover = try role([.move], folders: .only([support, done, bin]))
        func decide(_ role: Role, _ folder: FolderName, _ kind: FolderKind) -> Decision {
            role.decide(.move(to: folder, kind: kind), on: message(), now: now)
        }
        #expect(decide(mover, done, .ordinary) == .allowed)
        #expect(decide(mover, done, .unknown) == .refused(.destinationUnknown))
        #expect(decide(mover, bin, .trash) == .refused(.actionNotGranted(.trash)))
        // Outside the role, what kind of folder it is must not show.
        for kind in [FolderKind.ordinary, .trash, .unknown] {
            #expect(decide(mover, secret, kind).refusal?.answer == .notFound)
        }
        let both = try role([.move, .trash], folders: .only([support, done, bin]))
        #expect(decide(both, bin, .trash) == .allowed)
        #expect(decide(both, secret, .trash) == .refused(.destinationNotAllowed))
        let trasher = try role([.trash], folders: .only([support]))
        #expect(trasher.decide(.trash, on: message(), now: now) == .allowed)
        #expect(decide(trasher, bin, .trash) == .refused(.actionNotGranted(.move)))
    }

    // MARK: Outside the role

    @Test func hiddenMailLooksLikeMissingMail() throws {
        let members = try group([.address("ann@example.com")])
        let role = try role(folders: .only([support]), people: .only([members]), age: .atMost(seconds: day))
        let hidden: [(MessageFacts?, Refusal)] = [
            (nil, .notFound),
            (message(account: try AccountName("home")), .otherAccount),
            (message(folder: try FolderName("Private")), .folderNotAllowed),
            (message(from: "eve@example.com"), .peopleNotAllowed),
            (message(from: "ann@example.com eve"), .peopleUncertain),
            (message(received: now - day - 1), .tooOld),
            (message(received: nil), .dateUnknown),
            (message(received: now + 2 * day), .dateInFuture),
        ]
        #expect(role.decide(.read, on: message(), now: now) == .allowed)
        for (facts, reason) in hidden {
            for request in Self.requests {
                #expect(role.decide(request, on: facts, now: now) == .refused(reason))
            }
            #expect(reason.answer == .notFound)
            let reply = Composition.reply(to: facts, replyTo: noField)
            #expect(role.decideDraft(reply, in: work, now: now).refusal?.answer == .notFound)
            let send = SendRequest(account: work, to: mailboxes(["ann@example.com"]), cc: [], bcc: [], composition: reply)
            #expect(role.decide(send, now: now).refusal?.answer == .notFound)
        }
    }

    @Test func aMissingActionAnswersTheSameForAnyMail() throws {
        let role = try role([.headers], folders: .only([support]))
        for facts in [nil, message(), message(folder: try FolderName("Private"))] {
            #expect(role.decide(.read, on: facts, now: now) == .refused(.actionNotGranted(.read)))
        }
    }

    // MARK: Folders and age

    @Test func folders() throws {
        func allows(_ folders: Role.Folders, _ name: String) throws -> Bool {
            try role(folders: folders).decide(.read, on: message(folder: FolderName(name)), now: now) == .allowed
        }
        #expect(try allows(.any, "Whatever"))
        #expect(try !allows(.only([]), "Support"))
        #expect(try allows(.only([support]), "Support"))
        for name in ["support", "Support/Old", "Supports", "Old/Support", "*"] { #expect(try !allows(.only([support]), name)) }
        #expect(try allows(.only([FolderName("inbox")]), "Inbox"))
        #expect(try !allows(.only([FolderName("*")]), "Support"))
    }

    @Test func age() throws {
        let role = try role(age: .atMost(seconds: day))
        func decide(_ received: Int64?, now: Int64 = now) -> Decision {
            role.decide(.headers, on: message(received: received), now: now)
        }
        #expect(decide(now) == .allowed)
        #expect(decide(now - day) == .allowed)
        #expect(decide(now - day - 1) == .refused(.tooOld))
        #expect(decide(now + Role.clockTolerance) == .allowed)
        #expect(decide(now + Role.clockTolerance + 1) == .refused(.dateInFuture))
        #expect(decide(nil) == .refused(.dateUnknown))
        for received in [Int64.min, .max] {
            for now in [Int64.min, -1, 0, now, .max] where now != received { #expect(decide(received, now: now) != .allowed) }
        }
        #expect(try Policy.Role(
            name: "r", account: work, actions: [.headers], folders: .any, people: .anyone, age: .any, sending: nil
        ).decide(.headers, on: message(received: nil), now: now) == .allowed)
    }

    // MARK: Search

    @Test(arguments: SearchField.allCases) func searchNeedsWhatItReads(_ field: SearchField) throws {
        let needed = field.needs.union([.headers])
        #expect(try role(needed).decideSearch(of: [field], in: support, account: work) == .allowed)
        for action in needed {
            let role = try role(Set(Action.allCases).subtracting([action]))
            #expect(role.decideSearch(of: [field], in: support, account: work) == .refused(.actionNotGranted(action)))
        }
    }

    @Test func search() throws {
        let headers = try role([.headers], folders: .only([support]))
        #expect(headers.decideSearch(of: [], in: support, account: work) == .allowed)
        #expect(headers.decideSearch(of: [.from, .subject], in: support, account: work) == .allowed)
        #expect(headers.decideSearch(of: [.from, .messageText], in: support, account: work) == .refused(.actionNotGranted(.read)))
        // IMAP's own body search also looks in attachments.
        let reader = try role([.headers, .read])
        #expect(reader.decideSearch(of: [.messageText], in: support, account: work) == .allowed)
        for field in [SearchField.wholeBody, .everything] {
            #expect(reader.decideSearch(of: [field], in: support, account: work) == .refused(.actionNotGranted(.attachments)))
        }
        #expect(headers.decideSearch(of: [], in: try FolderName("Private"), account: work).refusal?.answer == .notFound)
        #expect(headers.decideSearch(of: [], in: support, account: try AccountName("home")).refusal?.answer == .notFound)
    }

    @Test func resultsAreFiltered() throws {
        let members = try group([.domain("example.com")])
        let role = try role([.headers], folders: .only([support]), people: .only([members]))
        let results = [
            message(received: 1), message(from: "eve@evil.example"), message(folder: try FolderName("Private")),
            message(from: "bob@example.com", received: 2), message(from: "ann@example.com, <"),
        ]
        #expect(role.visible(results, now: now, facts: { $0 }) == [results[0], results[3]])
        #expect(try Policy.Role(
            name: "r", account: work, actions: [.read], folders: .any, people: .anyone, age: .any, sending: nil
        ).visible(results, now: now, facts: { $0 }).isEmpty)
        let folders = [try FolderName("Private"), support]
        #expect(role.visibleFolders(folders, in: work) == [support])
        #expect(role.visibleFolders(folders, in: try AccountName("home")).isEmpty)
    }
}
