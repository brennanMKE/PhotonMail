import MailTestSupport
import AuditLog
import Foundation
import HTTPCore
import IMAP
import MailCore
import MailTransport
import Policy
import Synchronization
import Testing
@testable import PhotonMail

private typealias Outcome = Result<ReadingReply, MailWorkError>

private let ann = "From: Ann <ann@example.com>\nTo: work@example.com\nSubject: Boat"
private let stranger = "From: eve@example.net\nTo: work@example.com\nSubject: Salary"
private let mail = FakeMail(uid: 5, header: ann, flags: "$\(serverWords)")
private let folders = ["INBOX": [mail], "Boat": [], "Trash": [], "Spam": [], "Drafts": []]
private let uncertain = MailWorkError.uncertain(ReadingProblem.uncertain)

/// Everything but sending.
let everyChange = Set(Policy.Action.allCases).subtracting([.send])

private func draft(_ text: String = "Hello") throws -> DraftRequest {
    try DraftRequest(
        to: [OutgoingMailbox(address: "bob@example.com")], cc: [OutgoingMailbox(address: "carol@example.org")], subject: "Grüße", text: text)
}

/// One of each, for message `uid`.
private func changes(_ message: MailReference = reference(5)) throws -> [(ChangeRequest, Policy.Action)] {
    [(.setFlag(.seen, true, on: message), .label), (.move(message, to: folder("Boat")), .move), (.trash(message), .trash), (.draft(try draft()), .draft)]
}

private func isDone(_ outcome: Outcome) -> Bool { if case .success(.changed) = outcome { true } else { false } }
private func isNotDone(_ outcome: Outcome) -> Bool {
    switch outcome {
    case .failure(.notDone), .failure(.refused): true
    default: false
    }
}

/// `body` runs in a fixture with one message in `INBOX`.
private func run(_ role: Role? = try! makeRole(everyChange), _ body: (ReadingFixture) async throws -> Void) async throws {
    try await ReadingFixture.run(folders, role: role, body)
}

/// Agents' changes, from the command to the mail server.
@Suite(.timeLimit(.minutes(1))) struct ChangingWorkerTests {
    // MARK: Granted

    @Test func eachChangeIsMadeOnceAndHasTwoRecords() async throws {
        for (index, (request, action)) in try changes().enumerated() {
            // Only the action itself. None of them needs `headers`.
            try await run(try makeRole([action])) { fixture in
                let outcome = await fixture.perform(.change(request))
                let expected = [
                    ChangeReport(kind: .flag, message: reference(5)), ChangeReport(kind: .move, message: reference(1, in: "Boat")),
                    ChangeReport(kind: .trash, message: reference(1, in: "Trash")), ChangeReport(kind: .draft, message: reference(1, in: "Drafts")),
                ][index]
                #expect(outcome == .success(.changed(expected)))
                let sent = fixture.server.changes
                #expect(sent.count == 1)
                #expect(sent[0].hasPrefix([
                    #"UID STORE 5 +FLAGS (\Seen)"#, #"UID MOVE 5 "Boat""#, #"UID MOVE 5 "Trash""#, #"APPEND "Drafts" (\Draft \Seen) {"#,
                ][index]))
                let records = try fixture.records()
                #expect(records == ["\(action.rawValue) allowed", "\(action.rawValue) done"])
                let lines = try fixture.lines()
                #expect(lines.allSatisfy { $0["destination"] as? String == (action == .move ? "Boat" : nil) })
                #expect(lines.allSatisfy { $0["uid"] as? Int == (action == .draft ? nil : 5) })
            }
        }
    }

    @Test func flagsAndLabelsAreSetAndRemoved() async throws {
        try await run { fixture in
            let cases: [(Flag, String)] = [(.seen, #"\Seen"#), (.flagged, #"\Flagged"#), (.answered, #"\Answered"#), (try .keyword("Boat-2026"), "Boat-2026")]
            for (flag, name) in cases {
                for isSet in [true, true, false, false] {
                    let outcome = await fixture.perform(.change(.setFlag(flag, isSet, on: reference(5))))
                    #expect(isDone(outcome))
                    let flags = fixture.server.mail(in: "INBOX")[0].flags
                    #expect(flags.contains(name) == isSet && flags.contains(serverWords))
                }
            }
            // One that is right already needs no command.
            #expect(fixture.server.changes.count == 8)
        }
    }

    /// The draft as the server gets it.
    @Test func aDraftIsFromTheAccount() async throws {
        try await run { fixture in
            for text in ["one\nTo: eve@example.net\n\n.\nA9 DELETE INBOX", "", String(repeating: "é", count: 30_000)] {
                let outcome = await fixture.perform(.change(.draft(try draft(text))))
                #expect(isDone(outcome))
            }
            let drafts = fixture.server.drafts
            #expect(drafts.count == 3)
            var identifiers: Set<Substring> = []
            for draft in drafts {
                let header = draft[..<(try #require(draft.firstRange(of: "\r\n\r\n")).lowerBound)].split(separator: "\r\n")
                #expect(header.contains("From: ann@example.com") && header.contains("To: bob@example.com") && header.contains("Cc: carol@example.org"))
                #expect(header.contains("Date: Thu, 24 Dec 2026 00:28:00 +0000"))
                #expect(header.contains("Content-Type: text/plain; charset=utf-8"))
                #expect(!header.contains { $0.lowercased().hasPrefix("bcc") || $0.contains("eve@") })
                identifiers.formUnion(header.filter { $0.hasPrefix("Message-ID: <") && $0.hasSuffix("@example.com>") })
            }
            #expect(identifiers.count == 3)
        }
    }

    /// Where Trash and drafts are is told only to a role that may see those folders.
    @Test func folderNamesOutsideTheRoleAreNotTold() async throws {
        try await run(try makeRole(everyChange, folders: .only([folder("INBOX")]))) { fixture in
            let saved = await fixture.perform(.change(.draft(try draft())))
            #expect(saved == .success(.changed(ChangeReport(kind: .draft, message: nil))))
            let trashed = await fixture.perform(.change(.trash(reference(5))))
            #expect(trashed == .success(.changed(ChangeReport(kind: .trash, message: nil))))
            #expect(fixture.server.mail(in: "Trash").count == 1)
        }
    }

    // MARK: Refused

    @Test func anActionThatIsNotGrantedNeverReachesTheMailbox() async throws {
        for (request, action) in try changes() {
            try await run(try makeRole(everyChange.subtracting([action]))) { fixture in
                let outcome = await fixture.perform(.change(request))
                #expect(outcome == .failure(.refused("This role doesn't allow \"\(action.rawValue)\".")))
                let records = try fixture.records()
                #expect(records == ["\(action.rawValue) refused actionNotGranted:\(action.rawValue)"])
                #expect(fixture.server.connections == 0)
            }
        }
    }

    @Test func noRoleOrOneForAnotherAccountChangesNothing() async throws {
        for role in [nil, try makeRole(everyChange, account: "home")] {
            try await run(role) { fixture in
                for (request, action) in try changes() {
                    let outcome = await fixture.perform(.change(request))
                    if case .failure(.refused) = outcome {} else { Issue.record("\(outcome)") }
                    let record = try fixture.records().last
                    #expect(record == "\(action.rawValue) refused otherAccount")
                }
                #expect(fixture.server.connections == 0)
            }
        }
    }

    /// The same answer whatever the reason, also if the server has trouble with the message.
    @Test func hiddenAndMissingMessagesGiveEqualAnswers() async throws {
        let role = try makeRole(everyChange, folders: .only([folder("INBOX"), folder("Boat"), folder("Gone")]), people: ["ann@example.com"], age: .atMost(seconds: 86_400))
        let all = [
            FakeMail(uid: 1, header: stranger), FakeMail(uid: 2, header: ann, received: testNow - 86_401),
            FakeMail(uid: 3, header: "From: ann@example.com\nFrom: eve@example.net"), mail,
        ]
        let cases: [(MailReference, String)] = [
            (reference(1), "peopleNotAllowed"), (reference(2), "tooOld"), (reference(3), "peopleUncertain"), (reference(0), "notFound"),
            (reference(1, in: "Other"), "folderNotAllowed"), (reference(5, in: "Other"), "folderNotAllowed"), (reference(5, in: "Gone"), "notFound"),
        ]
        try await ReadingFixture.run(["INBOX": all, "Other": all, "Boat": [], "Trash": []], role: role) { fixture in
            for index in 0..<3 {
                func perform(_ message: MailReference) async throws -> Outcome { await fixture.perform(.change(try changes(message)[index].0)) }
                let missing = try await perform(reference(99))
                if case .failure(.refused(let text)) = missing { #expect(text.hasPrefix("Not found, or outside")) } else { Issue.record("\(missing)") }
                _ = fixture.server.takeCommands()
                for (hidden, reason) in cases {
                    let outcome = try await perform(hidden)
                    #expect(outcome == missing, "\(reason)")
                    let record = try fixture.records().last ?? ""
                    #expect(record.hasSuffix("refused \(reason)"))
                    // As many round trips as for a missing one, so nothing after the look at the header.
                    #expect(!fixture.server.takeCommands().contains { $0.hasPrefix("LIST") || $0.hasPrefix("SELECT") })
                }
                fixture.server.setFault { $0.hasPrefix("UID FETCH") ? .reply("NO [SERVERBUG]") : nil }
                let trouble = try await perform(reference(1))
                #expect(trouble == missing)
                fixture.server.setFault { _ in nil }
                // A made-up reference to a folder that was rebuilt says nothing about the message either.
                var rebuilt: [Outcome] = []
                for uid in [1, 5, 99] as [UInt32] { rebuilt.append(try await perform(reference(uid, uidValidity: 8))) }
                #expect(rebuilt[0] == rebuilt[1] && rebuilt[1] == rebuilt[2] && isNotDone(rebuilt[0]))
            }
            #expect(fixture.server.changes.isEmpty)
        }
    }

    /// The kind of a folder comes from the server's list. The name `Trash` alone says nothing.
    @Test func destinationsAreJudgedByTheServersList() async throws {
        let allowed = everyChange, withoutTrash = everyChange.subtracting([.trash])
        let marks = ["Trash": #"\Trash"#, "Spam": #"\Junk"#]
        let cases: [(name: String, actions: Set<Policy.Action>, uses: [String: String], record: String)] = [
            ("Trash", withoutTrash, marks, "refused actionNotGranted:trash"), ("Spam", withoutTrash, marks, "refused actionNotGranted:trash"),
            // Trash has a command of its own.
            ("Trash", allowed, marks, "failed destinationNotAllowed"), ("Spam", allowed, marks, "failed destinationNotAllowed"),
            // No folder is marked, so any could be Trash.
            ("Boat", allowed, [:], "refused destinationUnknown"), ("Trash", allowed, ["Spam": #"\Junk"#], "refused destinationUnknown"),
            ("Boat", allowed, ["Spam": #"\Junk"#], "refused destinationUnknown"),
            ("Nowhere", allowed, marks, "refused destinationUnknown"), ("boat", allowed, marks, "refused destinationUnknown"),
            ("INBOX", allowed, marks, "failed destinationNotAllowed"),
        ]
        for (name, actions, uses, expected) in cases {
            try await run(try makeRole(actions)) { fixture in
                fixture.server.setUses(uses)
                let outcome = await fixture.perform(.change(.move(reference(5), to: folder(name))))
                #expect(isNotDone(outcome))
                let record = try fixture.records().last
                #expect(record == "move \(expected)", "\(name)")
                #expect(fixture.server.changes.isEmpty)
            }
        }
        try await run(try makeRole(everyChange, folders: .only([folder("INBOX")]))) { fixture in
            let outside = await fixture.perform(.change(.move(reference(5), to: folder("Boat"))))
            let missing = await fixture.perform(.change(.move(reference(99), to: folder("Boat"))))
            #expect(outside == missing)
            let records = try fixture.records()
            #expect(records == ["move refused destinationNotAllowed", "move refused notFound"])
        }
    }

    @Test func trashAndDraftsNeedAMarkedFolder() async throws {
        let two = ["Trash": #"\Trash"#, "Boat": #"\Trash"#, "Drafts": #"\Drafts"#, "Spam": #"\Drafts"#]
        for uses in [[:], two] as [[String: String]] {
            try await run { fixture in
                fixture.server.setUses(uses)
                for request in [ChangeRequest.trash(reference(5)), .draft(try draft())] {
                    let outcome = await fixture.perform(.change(request))
                    if case .failure(.notDone(let text)) = outcome { #expect(text.contains("doesn't say which folder")) } else { Issue.record("\(outcome)") }
                }
                let records = try fixture.records()
                #expect(records == ["trash allowed", "trash failed destinationUnknown", "draft allowed", "draft failed destinationUnknown"])
                #expect(fixture.server.changes.isEmpty)
            }
        }
    }

    @Test func aServerWithoutMOVE() async throws {
        try await run { fixture in
            fixture.server.setCapabilities("UIDPLUS")
            for (request, _) in try changes()[1...2] {
                let outcome = await fixture.perform(.change(request))
                #expect(outcome == .failure(.notDone("This mail server has no safe way to move mail. Nothing was changed.")))
            }
            #expect(fixture.server.changes.isEmpty)
        }
    }

    // MARK: Audit log

    /// The record comes first. If it can't be written, whenever that starts, nothing is changed.
    @Test func withoutARecordNothingIsChanged() async throws {
        for (request, _) in try changes() {
            for moment in ["", "UID FETCH", "LIST"] {
                try await run { fixture in
                    if moment.isEmpty {
                        try fixture.breakLog()
                    } else {
                        // The log breaks while the message is looked at.
                        if case .draft = request { return }
                        if moment == "LIST", case .move = request {} else if moment == "LIST" { return }
                        fixture.server.setFault { command in
                            if command.hasPrefix(moment) { try? fixture.breakLog() }
                            return nil
                        }
                    }
                    let outcome = await fixture.perform(.change(request))
                    #expect(outcome == .failure(.notDone("PhotonMail can't do this now. The owner has to look at it. Nothing was changed.")))
                    #expect(fixture.server.changes.isEmpty && fixture.server.drafts.isEmpty)
                }
            }
        }
        // Not even a refusal is passed on.
        try await run(try makeRole([.headers])) { fixture in
            try fixture.breakLog()
            for (request, _) in try changes() {
                let outcome = await fixture.perform(.change(request))
                #expect(outcome == .failure(.notDone("PhotonMail can't do this now. The owner has to look at it. Nothing was changed.")))
            }
        }
    }

    /// The record is on the disk when the server gets the change.
    @Test func theRecordIsWrittenBeforeTheChange() async throws {
        for (request, action) in try changes() {
            try await run { fixture in
                let before = Before()
                fixture.server.setFault { command in
                    if ["UID STORE", "UID MOVE", "APPEND"].contains(where: { command.hasPrefix($0) }) { before.set((try? fixture.records()) ?? []) }
                    return nil
                }
                let outcome = await fixture.perform(.change(request))
                #expect(isDone(outcome))
                #expect(before.records == ["\(action.rawValue) allowed"])
            }
        }
    }

    /// If only the outcome can't be recorded, the agent must not hear that nothing happened.
    @Test func aLostOutcomeRecordDoesNotChangeTheAnswer() async throws {
        let isChange: @Sendable (String) -> Bool = { command in ["UID STORE", "UID MOVE", "APPEND"].contains { command.hasPrefix($0) } }
        for (request, _) in try changes() {
            for fault in [nil, .dropAfter, .reply("NO")] as [FakeMailbox.Fault?] {
                try await run { fixture in
                    fixture.server.setFault { command in
                        guard isChange(command) else { return nil }
                        try? fixture.breakLog()
                        return fault
                    }
                    let outcome = await fixture.perform(.change(request))
                    switch fault {
                    case nil: #expect(isDone(outcome))
                    case .dropAfter: #expect(outcome == .failure(uncertain))
                    default: #expect(outcome == .failure(.notDone("The mail server refused this. Nothing was changed.")))
                    }
                    #expect(fixture.server.changes.count == 1)
                }
            }
        }
    }

    // MARK: Trouble

    /// The connection breaks at every command in turn, before the server does it and after. Whatever happens,
    /// the server gets the change once at most, and the agent's answer is true.
    @Test func aBrokenConnectionAtEachStage() async throws {
        for (request, action) in try changes() {
            var stages: [String] = []
            try await run { fixture in
                _ = await fixture.perform(.change(request))
                stages = ["AUTHENTICATE"] + fixture.server.commands
            }
            #expect(stages.count == [.label: 6, .move: 8, .trash: 7, .draft: 3][action], "\(stages)")
            for stage in stages.indices {
                for fault in [FakeMailbox.Fault.bye, .dropAfter] {
                    try await run { fixture in
                        let counter = Before()
                        fixture.server.setFault { _ in counter.next() == stage ? fault : nil }
                        let outcome = await fixture.perform(.change(request))
                        let reachedServer = stage == stages.count - 1
                        // A server that hasn't asked for the draft yet doesn't have it.
                        let isBeforeDraft = action == .draft && { if case .bye = fault { true } else { false } }()
                        let isUncertain = reachedServer && !isBeforeDraft
                        #expect(isUncertain ? outcome == .failure(uncertain) : isNotDone(outcome), "\(stages[stage]): \(outcome)")
                        #expect(fixture.server.changes.count == (reachedServer ? 1 : 0))
                        #expect(fixture.server.connections == 1)
                        let records = try fixture.records()
                        #expect(records.last == "\(action.rawValue) " + (isUncertain ? "unknown" : "failed mailServerUnavailable"), "\(stages[stage])")
                        #expect(records.count <= 2)
                        // The next command gets a new connection.
                        fixture.server.setFault { _ in nil }
                        fixture.clock.advance(by: .seconds(60))
                        let next = await fixture.perform(.folders)
                        #expect(throws: Never.self) { try next.get() }
                        #expect(fixture.server.changes.count == (reachedServer ? 1 : 0))
                    }
                }
            }
        }
    }

    /// Every text of the server has a mark in it.
    @Test func theServersWordsNeverGetToTheAgent() async throws {
        let faults: [@Sendable (String) -> FakeMailbox.Fault?] = [
            { $0.hasPrefix("AUTHENTICATE") ? .reply("NO [AUTHENTICATIONFAILED]") : nil }, { $0.hasPrefix("LIST") ? .reply("NO") : nil },
            { $0.hasPrefix("SELECT") ? .reply("NO [NOPERM]") : nil }, { $0.hasPrefix("SELECT") ? .reply("BAD") : nil },
            { $0.hasSuffix("(UID FLAGS)") ? .reply("NO [\(serverWords)]") : nil }, { $0.hasPrefix("UID STORE") ? .reply("OK") : nil },
            { $0.hasPrefix("UID MOVE") ? .reply("OK") : nil }, { $0.hasPrefix("UID MOVE") ? .reply("NO [TRYCREATE]") : nil },
            { $0.hasPrefix("UID STORE") ? .bye : nil }, { $0.hasPrefix("APPEND") ? .reply("NO [TOOBIG]") : nil }, { _ in nil },
        ]
        for fault in faults {
            for (request, _) in try changes() {
                try await run { fixture in
                    fixture.server.setFault(fault)
                    let outcome = await fixture.perform(.change(request))
                    #expect(!texts(in: outcome).contains { $0.contains(serverWords) })
                    let log = try fixture.lines()
                    #expect(!log.isEmpty && !log.contains { "\($0)".contains(serverWords) })
                }
            }
        }
    }

    @Test func everyReasonHasAnAnswer() throws {
        let reasons: [ChangeResult.Reason] = [
            .notFound, .folderNotFound, .folderRebuilt, .readOnly, .sameFolder, .folderIsEmptied, .unknownFolder(.trash), .unknownFolder(.drafts), .cannotMove,
            .flagNotKept, .tooLarge(limit: 5), .tooLarge(limit: nil), .notASCII, .draftUnavailable, .badDraft, .refused(nil), .refused(.noPermission), .noEffect,
            .interrupted(.connectionLost), .interrupted(.folderRebuilt), .interrupted(.closed), .busy,
        ]
        for reason in reasons {
            let problem = ReadingProblem(reason)
            if case .failed = problem.result {} else { Issue.record("\(reason)") }
            switch problem.changeError(for: nil) {
            case .refused(let text): #expect(text.hasPrefix("Not found") && [.notFound, .folderNotFound].contains(reason))
            case .notDone(let text): #expect(text.hasSuffix(" Nothing was changed."))
            case let other: Issue.record("\(reason): \(other)")
            }
        }
    }

    // MARK: Cancelling

    /// Stopped by a shutdown while the server works on it: the change is finished and its outcome recorded.
    @Test func aCancelledChangeIsFinished() async throws {
        for (request, action) in try changes() {
            try await run { fixture in
                let commands = ["UID STORE", "UID MOVE", "APPEND"]
                fixture.server.setFault { command in commands.contains { command.hasPrefix($0) } ? .hold : nil }
                let change = Task { await fixture.perform(.change(request)) }
                while fixture.server.changes.isEmpty { try await pause() }
                change.cancel()
                fixture.server.release()
                let outcome = await change.value
                #expect(isDone(outcome))
                let records = try fixture.records()
                #expect(records == ["\(action.rawValue) allowed", "\(action.rawValue) done"])
            }
        }
    }

    // MARK: Drafts that can't be

    @Test func draftsAreChecked() throws {
        let bob = try OutgoingMailbox(address: "bob@example.com")
        #expect(throws: MessageError.noRecipients) { try DraftRequest(to: [], subject: "", text: "") }
        #expect(throws: MessageError.duplicateRecipient(index: 1)) { try DraftRequest(to: [bob], cc: [OutgoingMailbox(address: "BOB@example.com")], subject: "", text: "") }
        #expect(throws: MessageError.malformed(.address)) { try DraftRequest(to: [OutgoingMailbox(address: "é@example.com")], subject: "", text: "") }
        #expect(throws: MessageError.lineBreakOrNUL(.subject)) { try DraftRequest(to: [bob], subject: "a\r\nBcc: eve@example.net", text: "") }
        #expect(throws: MessageError.lineBreakOrNUL(.text)) { try DraftRequest(to: [bob], subject: "", text: "a\0") }
        #expect(throws: MessageError.tooLong(.subject, limit: 1000)) { try DraftRequest(to: [bob], subject: String(repeating: "x", count: 1001), text: "") }
        let many = try (0...100).map { try OutgoingMailbox(address: "a\($0)@example.com") }
        #expect(throws: MessageError.tooManyRecipients(limit: 100)) { try DraftRequest(to: many, subject: "", text: "") }
        #expect(throws: Never.self) { try DraftRequest(to: Array(many.dropLast()), subject: "", text: "") }
    }
}

/// What the fake server's fault closure saw.
private final class Before: Sendable {
    private let state = Mutex<(records: [String], count: Int)>(([], -1))
    var records: [String] { state.withLock { $0.records } }
    func set(_ records: [String]) { state.withLock { $0.records = records } }
    /// Counts from 0.
    func next() -> Int {
        state.withLock { state in
            state.count += 1
            return state.count
        }
    }
}
