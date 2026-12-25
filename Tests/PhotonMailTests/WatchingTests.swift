import Foundation
import HTTPCore
import MailTestSupport
import Policy
import Synchronization
import Testing
@testable import PhotonMail

private let ann = "From: Ann <ann@example.com>\nTo: work@example.com\nSubject: SUBJECTWORDS"
private let stranger = "From: eve@example.net\nTo: work@example.com\nSubject: HIDDENWORDS"
private let watch = "watch_folders"

private func folders(_ names: String...) -> String { #"{"folders":[\#(names.map { "\"\($0)\"" }.joined(separator: ","))]}"# }

extension ReadingServer {
    /// Opens a stream and watches `names`, and waits until that has begun.
    fileprivate func watching(_ names: String..., as authorization: String? = nil) async throws -> TestClient {
        let stream = try await openEvents(as: authorization)
        let list = names.map { "\"\($0)\"" }.joined(separator: ",")
        let (_, outcome) = try await command(watch, "{\"folders\":[\(list)]}", as: authorization)
        #expect(outcome.text.contains("\"watching\":[\(list)]"))
        _ = try await stream.read { text in names.allSatisfy { text.contains("event: watching\ndata: {\"folder\":\"\($0)\"}") } }
        try await waitForIdle(names)
        return stream
    }

    fileprivate func waitForIdle(_ names: [String]) async throws { while !Set(names).isSubset(of: mailbox.idling) { try await pause() } }

    /// Moves the clock once something sleeps until then.
    fileprivate func pass(to seconds: Int) async throws {
        let instant = ManualClock.Instant(offset: .seconds(seconds))
        while !clock.requestedSleeps.contains(instant) { try await pause() }
        clock.advance(by: clock.now.duration(to: instant))
    }

    /// A whole round in which new mail in `INBOX` is looked at and told. It begins at a multiple of 10 seconds.
    fileprivate func round(at seconds: Int) async throws {
        try await pass(to: seconds)
        try await pass(to: seconds + 2)
        try await waitForIdle(["INBOX"])
    }

    /// Records are written just after what they tell about.
    fileprivate func waitForRecords(_ count: Int) async throws { while try auditSteps().count < count { try await pause() } }

    fileprivate func waitForRecord(_ step: String) async throws { while try !auditSteps().contains(step) { try await pause() } }

    /// Nothing may be held or woken for watching. One timer is left, for the results of commands, which are kept for
    /// 15 minutes.
    fileprivate func waitUntilNobodyWatches() async throws {
        while !mailbox.idling.isEmpty || clock.sleeperCount > 1 { try await pause() }
    }
}

private func newMail(_ messages: String..., in folder: String = "INBOX") -> String {
    "event: new_mail\ndata: {\"folder\":\"\(folder)\",\"messages\":[\(messages.map { "\"\($0)\"" }.joined(separator: ","))]}\n\n"
}

@Suite(.timeLimit(.minutes(1))) struct WatchingTests {
    static let example = (watch, folders("INBOX"))

    private func run(
        _ mail: [String: [FakeMail]] = ["INBOX": [FakeMail(uid: 5, header: ann)], "Boat": [], "A": [], "B": [], "C": [], "D": []],
        role: Role? = nil, _ body: (ReadingServer) async throws -> Void
    ) async throws {
        try await ReadingServer.run(mail, role: try role ?? makeRole()) { server in
            server.mailbox.setCapabilities("IDLE MOVE UIDPLUS")
            try await body(server)
        }
    }

    // MARK: Hearing

    @Test func anAgentHearsOfNewMail() async throws {
        try await run { mail in
            let stream = try await mail.watching("INBOX")
            mail.mailbox.deliver(FakeMail(uid: 6, header: ann), FakeMail(uid: 8, header: ann))
            try await mail.round(at: 10)
            let text = try await stream.read { $0.contains("event: new_mail") }
            #expect(text.contains(newMail("7.8.INBOX", "7.6.INBOX")))
            #expect(try mail.auditSteps() == ["watch allowed", "notify allowed"])
            #expect(try mail.auditLines().allSatisfy { $0["folder"] as? String == "INBOX" && $0["agent"] as? String == "alice" })
            #expect(mail.mailbox.connections == 1)
            // The reference works.
            let (_, header) = try await mail.command("read_headers", #"{"message":"7.8.INBOX"}"#)
            #expect(header.text.contains("SUBJECTWORDS"))

            // Nothing that changes the mailbox was sent.
            let allowed = ["EXAMINE ", "IDLE", "UID SEARCH ", "UID FETCH "]
            #expect(mail.mailbox.commands.allSatisfy { command in allowed.contains { command.hasPrefix($0) } && !command.contains("BODY[") })
            // Nothing from mail is on the disk.
            #expect(try FileManager.default.contentsOfDirectory(atPath: mail.logFolder) == ["audit.jsonl"])
            let log = String(decoding: try #require(FileManager.default.contents(atPath: mail.logFolder + "/audit.jsonl")), as: UTF8.self)
            #expect(!log.contains("SUBJECTWORDS") && !log.contains("ann@") && !log.contains(serverWords))
        }
    }

    /// The main rule: what the role can't see leaves no trace, in the stream, in time or in the log.
    @Test func mailOutsideTheRoleIsNeverMentioned() async throws {
        let role = try makeRole(folders: .only([folder("INBOX")]), people: ["ann@example.com"], age: .atMost(seconds: 86_400))
        let hidden = [
            FakeMail(uid: 10, header: stranger), FakeMail(uid: 11, header: ann, received: testNow - 90_000), FakeMail(uid: 12, header: ann, received: nil),
            FakeMail(uid: 13, header: ann, received: testNow + 100_000), FakeMail(uid: 14, header: "From : ann@example.com\nSubject: HIDDENWORDS"),
            FakeMail(uid: 15, header: "Reply-To: ann@example.com\nBcc: ann@example.com\nSubject: from ann@example.com"),
        ]
        try await run(role: role) { mail in
            let stream = try await mail.watching("INBOX")
            for message in hidden { mail.mailbox.deliver(message) }
            try await mail.round(at: 10)
            #expect(try mail.auditSteps() == ["watch allowed"])
            // One that can be seen, together with more that can't.
            mail.mailbox.deliver(FakeMail(uid: 20, header: stranger), FakeMail(uid: 21, header: ann), FakeMail(uid: 22, header: stranger))
            try await mail.round(at: 20)
            let text = try await stream.read { $0.contains("event: new_mail") }
            #expect(text.contains(newMail("7.21.INBOX")))
            // Only the sign of life came before it.
            #expect(text.components(separatedBy: "event:").count == 2 && !text.contains("omitted"))
            #expect(try mail.auditSteps() == ["watch allowed", "notify allowed"])
        }
    }

    /// The agent hears at the same moment, whether or not hidden mail came just before.
    @Test func hiddenMailDoesNotChangeWhenAnAgentHears() async throws {
        for hasHidden in [false, true] {
            try await run(role: try makeRole(people: ["ann@example.com"])) { mail in
                let stream = try await mail.watching("INBOX")
                if hasHidden { mail.mailbox.deliver(FakeMail(uid: 10, header: stranger)) }
                if hasHidden { try await mail.pass(to: 10) } else { mail.clock.advance(by: .seconds(10)) }
                if hasHidden { try await mail.pass(to: 12) } else { mail.clock.advance(by: .seconds(2)) }
                try await mail.waitForIdle(["INBOX"])
                mail.mailbox.deliver(FakeMail(uid: 11, header: ann))
                try await mail.pass(to: 20)
                // It is known now, and not told yet.
                while !mail.clock.requestedSleeps.contains(.init(offset: .seconds(22))) { try await pause() }
                #expect(try !mail.auditSteps().contains("notify allowed"))
                try await mail.pass(to: 22)
                #expect(try await stream.read { $0.contains("event: new_mail") }.contains(newMail("7.11.INBOX")))
            }
        }
    }

    /// The role counts as it is when the agent would be told, not as it was when the message came.
    @Test func theRoleIsAskedAtThatMoment() async throws {
        try await run { mail in
            let stream = try await mail.watching("INBOX")
            mail.mailbox.deliver(FakeMail(uid: 6, header: stranger))
            try await mail.pass(to: 10)
            while !mail.clock.requestedSleeps.contains(.init(offset: .seconds(12))) { try await pause() }
            // Nobody says that it changed.
            mail.roles[alice.id] = try makeRole(people: ["ann@example.com"])
            try await mail.pass(to: 12)
            try await mail.waitForIdle(["INBOX"])
            mail.mailbox.deliver(FakeMail(uid: 7, header: ann))
            try await mail.round(at: 20)
            let text = try await stream.read { $0.contains("event: new_mail") }
            #expect(text.contains(newMail("7.7.INBOX")) && !text.contains("7.6."))
        }
    }

    /// It is asked again after the record was written.
    @Test func aRoleThatChangesDuringTheRecordCounts() async throws {
        try await run { mail in
            let stream = try await mail.watching("INBOX")
            mail.mailbox.deliver(FakeMail(uid: 6, header: stranger))
            try await mail.pass(to: 10)
            while !mail.clock.requestedSleeps.contains(.init(offset: .seconds(12))) { try await pause() }
            let narrow = try makeRole(people: ["ann@example.com"])
            // The second lookup from now on gives another role.
            let lookups = Counter()
            mail.roles.onLookup.withLock { $0 = { [roles = mail.roles] in if lookups.next() == 2 { roles[alice.id] = narrow } } }
            try await mail.pass(to: 12)
            try await mail.waitForIdle(["INBOX"])
            #expect(try mail.auditSteps().last == "notify allowed")
            mail.roles.onLookup.withLock { $0 = nil }
            mail.mailbox.deliver(FakeMail(uid: 7, header: ann))
            try await mail.round(at: 20)
            let text = try await stream.read { $0.contains("event: new_mail") }
            #expect(text.contains(newMail("7.7.INBOX")) && !text.contains("7.6."))
        }
    }

    @Test func manyMessagesAreOneEvent() async throws {
        try await run { mail in
            let stream = try await mail.watching("INBOX")
            // All at once, or the rest could come a round later.
            mail.mailbox.deliver((100..<145).map { FakeMail(uid: $0, header: $0 == 144 ? stranger : ann) })
            mail.roles[alice.id] = try makeRole(people: ["ann@example.com"])
            try await mail.round(at: 10)
            let text = try await stream.read { $0.contains("event: new_mail") }
            // Only what the role can see is counted.
            #expect(text.contains("\"messages\":[\"7.143.INBOX\",") && text.contains("\"7.124.INBOX\"],\"omitted\":24}"))
            #expect(text.components(separatedBy: "event:").count == 2)
        }
    }

    @Test func aBreakAndARebuiltFolder() async throws {
        try await run { mail in
            let stream = try await mail.watching("INBOX")
            mail.mailbox.dropIdlers()
            while !mail.mailbox.idling.isEmpty { try await pause() }
            mail.mailbox.deliver(FakeMail(uid: 6, header: ann))
            try await mail.pass(to: 5)
            try await mail.round(at: 10)
            #expect(try await stream.read { $0.contains("event: new_mail") }.contains(newMail("7.6.INBOX")))
            mail.mailbox.dropIdlers()
            while !mail.mailbox.idling.isEmpty { try await pause() }
            mail.mailbox.setUIDValidity(8)
            try await mail.pass(to: 22)
            #expect(try await stream.read { $0.contains("event: search_again") }.contains("event: search_again\ndata: {\"folder\":\"INBOX\"}\n\n"))
            #expect(mail.mailbox.connections == 3)
        }
    }

    // MARK: Who may watch

    @Test func onlyFoldersOfTheRole() async throws {
        let role = try makeRole(folders: .only([folder("INBOX"), folder("Missing")]))
        try await run(role: role) { mail in
            let stream = try await mail.openEvents()
            // One that exists and one that doesn't.
            var answers: [String] = []
            for name in ["Boat", "Nowhere"] {
                let (id, outcome) = try await mail.command(watch, folders("INBOX", name))
                #expect(outcome.text.contains(#""reason":"refused""#))
                answers.append(outcome.text.replacing(id, with: ""))
            }
            #expect(answers[0] == answers[1])
            #expect(try mail.auditSteps() == ["watch refused folderNotAllowed", "watch refused folderNotAllowed"])
            mail.roles[alice.id] = try makeRole([.read])
            #expect(try await mail.command(watch, folders("INBOX")).outcome.text.contains("doesn't allow \\\"headers\\\""))
            #expect(mail.mailbox.connections == 0)

            // The role names this one, so it can be told that the server doesn't have it.
            mail.roles[alice.id] = role
            _ = try await mail.command(watch, folders("Missing"))
            let text = try await stream.read { $0.contains("event: watch_ended") }
            #expect(text.contains(#"{"folder":"Missing","reason":"not_found"}"#) && !text.contains("event: watching"))
            #expect(try mail.auditSteps().suffix(2) == ["watch allowed", "watch failed notFound"])
        }
    }

    @Test func itNeedsAnOpenStreamWithTheSameToken() async throws {
        try await run { mail in
            #expect(try await mail.command(watch, folders("INBOX")).outcome.text.contains("Open the event stream"))
            let second = try mail.issueToken(to: Agent(id: alice.id, tokenID: "a2"))
            let other = try await mail.openEvents(as: second)
            #expect(try await mail.command(watch, folders("INBOX")).outcome.text.contains("Open the event stream"))
            #expect(try mail.auditSteps() == ["watch refused cancelled", "watch refused cancelled"] && mail.mailbox.connections == 0)

            // The other token's stream doesn't hear what this one watches.
            let stream = try await mail.watching("INBOX")
            mail.mailbox.deliver(FakeMail(uid: 6, header: ann))
            try await mail.round(at: 10)
            _ = try await stream.read { $0.contains(newMail("7.6.INBOX")) }
            let (id, _) = try await mail.command("list_folders", as: second)
            #expect(try await !other.read { $0.contains(id) }.contains("new_mail"))
        }
    }

    @Test func argumentsAreChecked() async throws {
        try await run { mail in
            for body in ["{}", #"{"folders":"INBOX"}"#, #"{"folders":[""]}"#, #"{"folders":[1]}"#, folders("A", "B", "C", "D"), #"{"folders":[],"x":1}"#] {
                let response = try await mail.request("POST", "/mail/accounts/work/commands/watch_folders", headers: [MailServer.json], body: body)
                #expect(response.status == 400, "\(body)")
            }
        }
    }

    @Test func connectionsAreFew() async throws {
        try await run { mail in
            mail.roles[bob.id] = try makeRole()
            let second = try mail.issueToken(to: bob)
            let mine = try await mail.watching("A", "B", "C")
            // Folders that somebody watches already cost nothing, and there are two connections left.
            let theirs = try await mail.watching("C", "D", "INBOX", as: second)
            #expect(mail.mailbox.idling == ["A", "B", "C", "D", "INBOX"] && mail.mailbox.connections == 5)
            let (_, outcome) = try await mail.command(watch, folders("Boat", "A", "B"))
            #expect(outcome.text.contains("can't watch these folders too"))
            #expect(try mail.auditSteps().last == "watch refused tooManyFolders")
            // Nothing changed.
            #expect(mail.mailbox.idling.count == 5)
            _ = try await mail.command(watch, folders("A"))
            while mail.mailbox.idling != ["A", "C", "D", "INBOX"] { try await pause() }
            _ = try await mail.command(watch, folders("A", "Boat"))
            _ = try await mine.read { $0.contains("event: watching\ndata: {\"folder\":\"Boat\"}") }
            try await mail.waitForIdle(["A", "Boat", "C", "D", "INBOX"])
            #expect(mail.mailbox.idling.count == 5)
            await theirs.transport.close(.abort)
        }
    }

    /// Each hears only what its own role allows.
    @Test func agentsShareAConnection() async throws {
        try await run(role: try makeRole(people: ["ann@example.com"])) { mail in
            mail.roles[bob.id] = try makeRole(people: ["eve@example.net"])
            let second = try mail.issueToken(to: bob)
            let (mine, theirs) = (try await mail.watching("INBOX"), try await mail.watching("INBOX", as: second))
            #expect(mail.mailbox.connections == 1)
            mail.mailbox.deliver(FakeMail(uid: 6, header: ann), FakeMail(uid: 7, header: stranger))
            try await mail.round(at: 10)
            #expect(try await mine.read { $0.contains("event: new_mail") }.contains(newMail("7.6.INBOX")))
            #expect(try await theirs.read { $0.contains("event: new_mail") }.contains(newMail("7.7.INBOX")))

            // One of them stops, and the other still hears.
            _ = try await mail.command(watch, folders())
            try await mail.waitForRecord("watch done")
            mail.mailbox.deliver(FakeMail(uid: 8, header: ann), FakeMail(uid: 9, header: stranger))
            try await mail.round(at: 20)
            #expect(try await theirs.read { $0.contains("event: new_mail") }.contains(newMail("7.9.INBOX")))
            let (id, _) = try await mail.command("list_folders")
            #expect(try await !mine.read { $0.contains(id) }.contains("new_mail"))
            #expect(mail.mailbox.idling == ["INBOX"])
        }
    }

    // MARK: Ending

    @Test func aRevokedTokenEndsItAtOnce() async throws {
        try await run { mail in
            let stream = try await mail.watching("INBOX")
            mail.mailbox.deliver(FakeMail(uid: 6, header: ann))
            try await mail.pass(to: 10)
            #expect(mail.service.revoke(alice.tokenID))
            // The end of the stream. The connection stays open for the next request.
            let end = try await stream.read { $0.hasSuffix("\r\n0\r\n\r\n") }
            #expect(end.contains("\"reason\":\"token_refused\"") && !end.contains("new_mail"))
            try await mail.waitUntilNobodyWatches()
            try await mail.waitForRecords(2)
            #expect(try mail.auditSteps() == ["watch allowed", "watch refused tokenRevoked"])
        }
    }

    @Test func aRoleWithoutTheFolderEndsIt() async throws {
        try await run { mail in
            let stream = try await mail.watching("INBOX", "Boat")
            mail.roles[alice.id] = try makeRole(folders: .only([folder("Boat")]))
            mail.service.handOff.recheckStreams()
            let text = try await stream.read { $0.contains("event: watch_ended") }
            #expect(text.contains(#"{"folder":"INBOX","reason":"not_allowed"}"#))
            while mail.mailbox.idling != ["Boat"] { try await pause() }
            #expect(try mail.auditSteps().last == "watch refused folderNotAllowed")
        }
    }

    @Test func aLostRoleEndsIt() async throws {
        try await run { mail in
            let stream = try await mail.watching("INBOX")
            mail.roles[alice.id] = nil
            mail.service.handOff.recheckStreams()
            #expect(try await stream.read { $0.hasSuffix("\r\n0\r\n\r\n") }.contains("\"reason\":\"account_refused\""))
            try await mail.waitUntilNobodyWatches()
            try await mail.waitForRecords(2)
            #expect(try mail.auditSteps() == ["watch allowed", "watch refused otherAccount"])
        }
    }

    /// No connection, no timer and no wake-up.
    @Test func withNobodyWatchingNothingHappens() async throws {
        try await run { mail in
            #expect(mail.clock.requestedSleeps.isEmpty)
            let stream = try await mail.watching("INBOX")
            _ = try await mail.command(watch, folders())
            // Only the stream's own sign of life is left, and the timer for results.
            while !mail.mailbox.idling.isEmpty || mail.clock.sleeperCount > 2 { try await pause() }
            _ = try await mail.command(watch, folders("INBOX"))
            try await mail.waitForIdle(["INBOX"])
            await stream.transport.close(.abort)
            // Its end is noticed at the next sign of life.
            try await mail.pass(to: 15)
            try await mail.waitUntilNobodyWatches()
            try await mail.waitForRecords(4)
            // The results of the commands are forgotten.
            while mail.clock.sleeperCount > 0 {
                mail.clock.advance(by: .seconds(900))
                try await pause()
            }
            let (sleeps, connections) = (mail.clock.requestedSleeps.count, mail.mailbox.connections)
            mail.mailbox.deliver(FakeMail(uid: 6, header: ann))
            for _ in 0..<48 {
                mail.clock.advance(by: .seconds(1800))
                await Task.yield()
            }
            #expect(mail.clock.requestedSleeps.count == sleeps && mail.clock.sleeperCount == 0 && mail.mailbox.connections == connections)
            #expect(try mail.auditSteps() == ["watch allowed", "watch done", "watch allowed", "watch done"])
        }
    }

    /// Nothing is told that can't be written down.
    @Test func withoutTheLogNothingIsTold() async throws {
        try await run { mail in
            let stream = try await mail.watching("INBOX")
            try FileManager.default.removeItem(atPath: mail.logFolder)
            mail.mailbox.deliver(FakeMail(uid: 6, header: ann))
            try await mail.pass(to: 10)
            try await mail.pass(to: 12)
            let text = try await stream.read { $0.contains("event: watch_ended") }
            #expect(text.contains(#"{"folder":"INBOX","reason":"unavailable"}"#) && !text.contains("new_mail"))
            while !mail.mailbox.idling.isEmpty { try await pause() }
            #expect(try await mail.command(watch, folders("INBOX")).outcome.text.contains("The owner has to look at it"))
        }
    }

    @Test func stoppingTheServerIsWrittenDown() async throws {
        let path = try ReadingServer.makeFolder()
        defer { try? FileManager.default.removeItem(atPath: path) }
        try await ReadingServer.run(["INBOX": []], role: try makeRole(), in: path) { mail in
            mail.mailbox.setCapabilities("IDLE")
            _ = try await mail.watching("INBOX")
        }
        let log = String(decoding: try #require(FileManager.default.contents(atPath: path + "/audit.jsonl")), as: UTF8.self)
        #expect(log.split(separator: "\n").map { $0.contains(#""action":"watch""#) } == [true, true] && log.contains(#""result":"done""#))
    }
}

private final class Counter: Sendable {
    private let count = Mutex(0)
    func next() -> Int {
        count.withLock { count in
            count += 1
            return count
        }
    }
}

/// Lets others go on. A test that waits for ever ends at its time limit.
private func pause() async throws {
    try Task.checkCancellation()
    await Task.yield()
}
