import HTTPCore
import IMAP
import MailCore
import MailTestSupport
import MailTransport
import Synchronization
import Testing

@Suite(.timeLimit(.minutes(1))) struct SessionTests {
    typealias TestClient = Client<TestConnection.Client, ManualClock>

    static let credentials = try! Credentials(user: "ann@example.com", password: "secret")
    static let work = try! FolderName("Work", encoding: .modifiedUTF7)

    /// A server that logs in without extra questions, in one round trip.
    static let login: [ScriptedServer.Step] = [
        .send("* OK [CAPABILITY IMAP4rev1 SASL-IR AUTH=PLAIN] hello"),
        .expectTagged("AUTHENTICATE PLAIN AGFubkBleGFtcGxlLmNvbQBzZWNyZXQ="),
        .reply("OK [CAPABILITY IMAP4rev1 ESEARCH UNSELECT LITERAL-] in"),
    ]
    static let open: [ScriptedServer.Step] = login + [
        .expectTagged("EXAMINE \"Work\""), .send("* 3 EXISTS"), .send("* OK [UIDVALIDITY 9] ok"), .send("* OK [UIDNEXT 40] ok"),
        .reply("OK [READ-ONLY] opened"),
    ]

    static func run<R: Sendable>(
        _ script: [ScriptedServer.Step], clock: ManualClock = ManualClock(), _ body: nonisolated(nonsending) (TestClient) async throws -> R
    ) async throws -> (result: R, commands: [String]) {
        try await ScriptedServer.run(script, clock: clock) { input, output in
            try await body(TestClient(input: input, output: output, clock: clock))
        }
    }

    /// Runs a script in which the client ends with an error, and returns that.
    static func error(_ script: [ScriptedServer.Step], _ body: nonisolated(nonsending) (TestClient) async throws -> Void) async throws -> SessionError? {
        try await run(script) { client in
            do {
                try await body(client)
                return nil
            } catch let error as SessionError { return error }
        }.result
    }

    // MARK: Login

    @Test func logsInWithOneRoundTrip() async throws {
        let (state, commands) = try await Self.run(Self.login) { client in
            let result = try await client.logIn(Self.credentials)
            #expect(result.condition == .ok)
            #expect(client.session.capabilities?.has("esearch") == true)
            #expect(client.session.capabilities?.has("AUTH=PLAIN") == false)
            return client.session.state
        }
        #expect(state == .authenticated)
        #expect(commands.count == 1)
    }

    /// The oldest kind of server: it says nothing by itself and has only `LOGIN`.
    @Test func logsInToAPlainServer() async throws {
        let (_, commands) = try await Self.run([
            .send("* OK hello"), .expectTagged("CAPABILITY"), .send("* CAPABILITY IMAP4rev1"), .reply("OK"),
            .expectTagged(#"LOGIN "ann@example.com" "secret""#), .reply("OK in"),
            .expectTagged("CAPABILITY"), .send("* CAPABILITY IMAP4rev1 IDLE"), .reply("OK"),
        ]) { client in
            let result = try await client.logIn(Self.credentials)
            #expect(result.condition == .ok)
            #expect(client.session.capabilities?.has("IDLE") == true)
        }
        #expect(commands.count == 3)
    }

    @Test func waitsForTheServerBeforeThePassword() async throws {
        _ = try await Self.run([
            .send("* OK [CAPABILITY IMAP4rev1 AUTH=PLAIN] hello"), .expectTagged("AUTHENTICATE PLAIN"), .send("+ "),
            .expectLine("AGFubkBleGFtcGxlLmNvbQBzZWNyZXQ="), .reply("OK [CAPABILITY IMAP4rev1] in"),
        ]) { client in
            let result = try await client.logIn(Self.credentials)
            #expect(result.condition == .ok)
        }
    }

    /// A server that refuses the method never gets the password.
    @Test func aRefusedMethodGetsNoPassword() async throws {
        let (result, commands) = try await Self.run([
            .send("* OK [CAPABILITY IMAP4rev1 AUTH=PLAIN] hello"), .expectTagged("AUTHENTICATE PLAIN"), .reply("NO [AUTHENTICATIONFAILED] no"),
        ]) { client in try await client.logIn(Self.credentials) }
        #expect(result.condition == .no)
        #expect(result.reason == .login)
        #expect(result.serverText == "no")
        #expect(commands.count == 1)
    }

    @Test func respectsLoginDisabled() async throws {
        _ = try await Self.run([.send("* OK [CAPABILITY IMAP4rev1 LOGINDISABLED] hello")]) { client in
            await #expect(throws: CommandRefusal.notSupported) { _ = try await client.logIn(Self.credentials) }
        }
    }

    @Test func neverLogsInWithoutTLS() throws {
        var session = Session(isSecure: false)
        guard case .ready = session.handle(.response(try ResponseReaderTests.response("* OK [CAPABILITY AUTH=PLAIN] hello"))) else {
            Issue.record("no greeting"); return
        }
        for command in [Command.login(Self.credentials), .authenticate(Self.credentials)] {
            guard case .refuse(.notSecure) = session.handle(.command(command)) else { Issue.record("not refused"); return }
        }
    }

    // MARK: Which commands when

    static func isRefused(_ action: Session.Action, _ refusal: CommandRefusal) -> Bool {
        if case .refuse(refusal) = action { true } else { false }
    }

    @Test func commandsNeedTheRightState() throws {
        let fetch = Command.fetch(try UIDSet([1...1]), [], uidValidity: 9)
        let search = Command.search(try SearchQuery([]))
        var session = Session(isSecure: true)
        #expect(Self.isRefused(session.handle(.command(.noop)), .wrongState))
        _ = session.handle(.response(try ResponseReaderTests.response("* OK [CAPABILITY IMAP4rev1 UNSELECT ENABLE UTF8=ACCEPT] hello")))
        for command in [.list, .status(Self.work), .examine(Self.work), .unselect, search, fetch, .enableUTF8] {
            #expect(Self.isRefused(session.handle(.command(command)), .wrongState))
        }
        _ = session.handle(.command(.login(Self.credentials)))
        #expect(Self.isRefused(session.handle(.command(.noop)), .busy))
        _ = session.handle(.response(try ResponseReaderTests.response("A1 OK [CAPABILITY IMAP4rev1] in")))
        for command in [.unselect, search, fetch, .login(Self.credentials)] {
            #expect(Self.isRefused(session.handle(.command(command)), .wrongState))
        }
        #expect(Self.isRefused(session.handle(.command(.enableUTF8)), .notSupported))
    }

    // MARK: Folders

    @Test func opensSearchesAndFetches() async throws {
        let (_, commands) = try await Self.run(Self.open + [
            .expectTagged("UID SEARCH RETURN (COUNT ALL) UNSEEN"), .send(#"* ESEARCH (TAG "other") UID ALL 1"#),
            .send(#"* ESEARCH (TAG "A3") UID COUNT 2 ALL 5,7"#), .reply("OK"),
            .expectTagged("UID FETCH 5 (UID BODY.PEEK[1])"), .send("* 2 FETCH (FLAGS (\\Seen))"),
            .send("* 1 FETCH (UID 5 BODY[1] {11}"), .sendBytes(Array("hello\r\nyou!".utf8)), .send(")"), .send("* 4 EXISTS"), .reply("OK"),
            .expectTagged("NOOP"), .send("* 1 EXPUNGE"), .reply("OK"),
            .expectTagged("UNSELECT"), .reply("OK"),
            .expectTagged("LOGOUT"), .send("* BYE"), .reply("OK"),
        ]) { client in
            _ = try await client.logIn(Self.credentials)
            #expect(try await client.perform(.examine(Self.work)).condition == .ok)
            guard case .open(let folder) = client.session.state else { Issue.record("not open"); return }
            #expect((folder.uidValidity, folder.uidNext, folder.messageCount) == (9, 40, 3))

            var found: [[ClosedRange<UInt32>]] = []
            _ = try await client.perform(.search(try SearchQuery([.unseen]))) { delivery in
                if case .response(let response) = delivery, case .extendedSearch(let result) = response.content { found.append(result.all) }
            }
            #expect(found == [[5...5, 7...7]])

            var body = ""
            var uids: [UInt32?] = []
            _ = try await client.perform(.fetch(try UIDSet([5...5]), [.section(try .part([1]))], uidValidity: 9)) { delivery in
                switch delivery {
                case .sectionStart(let size): #expect(size == 11)
                case .sectionPiece(let view, let buffer): body += view.string(in: buffer)
                case .response(let response): if case .fetch(let message) = response.content { uids.append(message.uid) }
                }
            }
            #expect(body == "hello\r\nyou!")
            #expect(uids == [5])

            _ = try await client.perform(.noop)
            guard case .open(let changed) = client.session.state else { Issue.record("not open"); return }
            #expect(changed.messageCount == 3)
            _ = try await client.perform(.unselect)
            #expect(client.session.state == .authenticated)
            #expect(try await client.perform(.logout).condition == .ok)
            #expect(client.session.state == .closed)
        }
        #expect(commands.count == 7)
    }

    @Test func listsFoldersAndTheirStatus() async throws {
        let (names, _) = try await Self.run(Self.login + [
            .expectTagged(#"LIST "" "*""#), .send(#"* LIST () "/" INBOX"#), .send(#"* LIST (\Sent) "/" "Sent""#), .reply("OK"),
            .expectTagged(#"STATUS "Work" (MESSAGES UIDNEXT UIDVALIDITY UNSEEN)"#), .send("* STATUS Work (MESSAGES 3)"), .reply("OK"),
        ]) { client in
            _ = try await client.logIn(Self.credentials)
            var names: [String] = []
            _ = try await client.perform(.list) { delivery in
                if case .response(let response) = delivery, case .list(let folder) = response.content { names.append(response.text(folder.name)) }
            }
            _ = try await client.perform(.status(Self.work)) { delivery in
                if case .response(let response) = delivery, case .folderStatus(let status) = response.content { #expect(status.messages == 3) }
            }
            return names
        }
        #expect(names == ["INBOX", "Sent"])
    }

    /// Old references aren't even sent to the server.
    @Test func aRebuiltFolderRefusesOldUIDs() async throws {
        let (_, commands) = try await Self.run(Self.open) { client in
            _ = try await client.logIn(Self.credentials)
            _ = try await client.perform(.examine(Self.work))
            let old = Command.fetch(try UIDSet([5...5]), [.flags], uidValidity: 8)
            await #expect(throws: CommandRefusal.folderRebuilt) { _ = try await client.perform(old) }
        }
        #expect(commands.count == 2)
    }

    @Test func aFolderThatDoesNotOpenLeavesNoneOpen() async throws {
        _ = try await Self.run(Self.open + [
            .expectTagged("EXAMINE \"Work\""), .reply("NO [NONEXISTENT] gone"), .expectTagged("EXAMINE \"Work\""), .send("* 3 EXISTS"), .reply("OK"),
        ]) { client in
            _ = try await client.logIn(Self.credentials)
            _ = try await client.perform(.examine(Self.work))
            let result = try await client.perform(.examine(Self.work))
            #expect(result.reason == .notFound)
            #expect(client.session.state == .authenticated)
            // No UIDVALIDITY.
            #expect(try await client.perform(.examine(Self.work)).condition == .unusableFolder)
            #expect(client.session.state == .authenticated)
        }
    }

    // MARK: Endings

    static let endings: [(String, SessionError, SessionError.Retry)] = [
        ("* BYE [UNAVAILABLE] later", .closedByServer(.temporary), .later), ("* BYE", .closedByServer(nil), .later),
        ("A99 OK wrong", .protocolViolation, .never), ("+ go on", .protocolViolation, .never), ("* 1 FETCH (UID", .unreadable(.malformed), .never),
        ("* PREAUTH hi", .protocolViolation, .never), ("* OK [UIDVALIDITY 10] new", .folderRebuilt, .now),
        ("* 1 FETCH (UID 6 BODY[] {0}\r\n)", .protocolViolation, .never), ("* 1 FETCH (BODY[] {0}\r\n)", .protocolViolation, .never),
    ]

    @Test(arguments: endings) func theServerEndsIt(_ line: String, _ expected: SessionError, _ retry: SessionError.Retry) async throws {
        let error = try await Self.error(Self.open + [.expectTagged("UID FETCH 5 (UID FLAGS)"), .send(line), .expectEnd]) { client in
            _ = try await client.logIn(Self.credentials)
            _ = try await client.perform(.examine(Self.work))
            _ = try await client.perform(.fetch(try UIDSet([5...5]), [.flags], uidValidity: 9))
        }
        #expect(error == expected)
        #expect(expected.retry == retry)
    }

    @Test(arguments: [ScriptedServer.Step.close, .drop]) func theConnectionBreaks(_ step: ScriptedServer.Step) async throws {
        let error = try await Self.error(Self.login + [.expectTagged("NOOP"), step]) { client in
            _ = try await client.logIn(Self.credentials)
            _ = try await client.perform(.noop)
        }
        #expect(error == .connectionLost)
    }

    @Test(arguments: ["* PREAUTH hi", "* 1 EXISTS", "A1 OK hi", "+ hi", "* NO hi"]) func badGreetings(_ line: String) async throws {
        let error = try await Self.error([.send(line), .expectEnd]) { client in _ = try await client.logIn(Self.credentials) }
        #expect(error == .protocolViolation)
    }

    @Test func aSilentServerTimesOut() async throws {
        let clock = ManualClock()
        let (loggedIn, signal) = AsyncStream.makeStream(of: Void.self)
        let isDone = Atomic(false)
        async let ended = Self.run(Self.login + [.expectTagged("NOOP"), .expectEnd], clock: clock) { client -> SessionError? in
            defer { isDone.store(true, ordering: .relaxed) }
            _ = try await client.logIn(Self.credentials)
            signal.finish()
            do {
                _ = try await client.perform(.noop)
                return nil
            } catch let error as SessionError { return error }
        }
        for await _ in loggedIn {}
        // The command may start after the first advance, so go on until it gives up.
        while !isDone.load(ordering: .relaxed) {
            clock.advance(by: .seconds(60))
            await Task.yield()
        }
        let (error, _) = try await ended
        #expect(error == .timedOut)
        #expect(error?.retry == .later)
    }
}
