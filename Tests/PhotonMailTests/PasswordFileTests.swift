import AuditLog
import Foundation
import HTTPCore
import MailTransport
import Synchronization
import Testing
@testable import PhotonMail

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Users of the machine that ``FakeRoot`` acts out.
private let mailUser: uid_t = 4242, person: uid_t = 501

/// The calls of a program that runs as root, made by one that doesn't. Files of the user of this test count as
/// root's, unless they were given to somebody. Nothing really changes its owner.
final class FakeRoot: PasswordFileCalls {
    enum Call: Equatable { case changeOwner, write, forceToDisk, rename }

    private struct State {
        var owners: [ino_t: uid_t] = [:]
        /// How many calls work before one fails.
        var callsLeft: Int?
        var calls: [Call] = []
        /// The size of each file when it was given away.
        var sizes: [Int] = []
    }

    let user: uid_t
    let sudoUser: uid_t?
    private let state = Mutex(State())
    private let system = SystemFileCalls()

    init(user: uid_t = 0, sudoUser: uid_t? = person) { (self.user, self.sudoUser) = (user, sudoUser) }

    var calls: [Call] { state.withLock { $0.calls } }
    var sizes: [Int] { state.withLock { $0.sizes } }
    func fail(after count: Int?) { state.withLock { ($0.callsLeft, $0.calls) = (count, []) } }

    func give(_ path: String, to user: uid_t) throws {
        var status = stat()
        try #require(lstat(path, &status) == 0)
        state.withLock { $0.owners[status.st_ino] = user }
    }

    func owner(of path: String) throws -> uid_t {
        var status = stat()
        try #require(lstat(path, &status) == 0)
        return owner(of: status)
    }

    func owner(of status: stat) -> uid_t { state.withLock { $0.owners[status.st_ino] } ?? (status.st_uid == geteuid() ? 0 : status.st_uid) }

    func changeOwner(of file: Int32, to user: uid_t, group: gid_t) throws(SystemError) {
        try note(.changeOwner)
        var status = stat()
        guard fstat(file, &status) == 0 else { throw SystemError(code: errno) }
        state.withLock { state in
            state.owners[status.st_ino] = user
            state.sizes.append(Int(status.st_size))
        }
    }

    func write(_ bytes: ArraySlice<UInt8>, to file: Int32) throws(SystemError) -> Int {
        try note(.write)
        // In pieces, so that a failure can come in the middle.
        return try system.write(bytes.prefix(100), to: file)
    }

    func truncate(_ file: Int32, to size: Int64) throws(SystemError) { throw SystemError(code: EINVAL) }

    func rename(_ name: String, to newName: String, in folder: Int32) throws(SystemError) {
        try note(.rename)
        try system.rename(name, to: newName, in: folder)
    }

    func forceToDisk(_ file: Int32, in folder: Int32) throws(SystemError) { try note(.forceToDisk) }

    private func note(_ call: Call) throws(SystemError) {
        let fails = state.withLock { state in
            state.calls.append(call)
            if state.callsLeft == 0 { return true }
            state.callsLeft? -= 1
            return false
        }
        if fails { throw SystemError(code: ENOSPC) }
    }
}

/// A folder in `$TMPDIR` with `etc/c.json` and `data`. Its path has no link in it.
private final class Place: Sendable {
    let path: String
    var configuration: String { path + "/etc/c.json" }
    var data: String { path + "/data" }
    var passwords: String { data + "/passwords" }
    var file: PasswordFile { PasswordFile(dataFolder: data) }

    init() throws {
        let folder = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(folder) }
        path = String(cString: folder) + "/passwords-\(UUID().uuidString)"
        for (folder, mode) in [(path, 0o755), (path + "/etc", 0o755), (data, 0o700)] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false)
            try setMode(mode, of: folder)
        }
        try writeConfiguration(dataFolder: data)
    }
    deinit { try? FileManager.default.removeItem(atPath: path) }

    func setMode(_ mode: Int, of path: String) throws { try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path) }
    func text(_ path: String? = nil) throws -> String { try String(contentsOfFile: path ?? passwords, encoding: .utf8) }
    func names() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: data).sorted() }

    func write(_ text: String, to path: String? = nil, mode: Int = 0o600) throws {
        try Data(text.utf8).write(to: URL(filePath: path ?? passwords))
        try setMode(mode, of: path ?? passwords)
    }

    static func text(dataFolder: String, user: String = "me", imap: String = "imap.example.com", smtp: String = "smtp.example.com", port: Int = 993) -> String {
        func account(_ name: String) -> String {
            #""\#(name)": {"address": "\#(name)@example.com", "user": "\#(user)", "imap": {"server": "\#(imap)", "port": \#(port)}, "smtp": {"server": "\#(smtp)", "port": 465}}"#
        }
        return #"{"version": 1, "groups": {}, "dataFolder": "\#(dataFolder)", "accounts": {\#(account("work")), \#(account("home"))}, "roles": {}, "agents": {}}"#
    }

    func writeConfiguration(dataFolder: String) throws { try write(Self.text(dataFolder: dataFolder), to: configuration, mode: 0o644) }

    static func accounts(user: String = "me", imap: String = "imap.example.com", smtp: String = "smtp.example.com", port: Int = 993) throws -> [MailConfiguration.Account] {
        let check = ConfigurationFile.check(Array(text(dataFolder: "/data", user: user, imap: imap, smtp: smtp, port: port).utf8))
        return try #require(check.configuration, "\(check.problems)").accounts
    }
}

private func answer(_ file: PasswordFile, _ account: MailConfiguration.Account) async -> Result<String, PasswordProblem> {
    do throws(PasswordProblem) { return .success(try await file.password(for: account)) } catch { return .failure(error) }
}

private func problem(_ body: () throws(PasswordFile.Problem) -> Void) -> PasswordFile.Problem? {
    do throws(PasswordFile.Problem) {
        try body()
        return nil
    } catch {
        return error
    }
}

private func statesProblem(_ file: PasswordFile, _ accounts: [MailConfiguration.Account]) async -> PasswordFile.Problem? {
    do throws(PasswordFile.Problem) {
        _ = try await file.states(of: accounts)
        return nil
    } catch {
        return error
    }
}

// MARK: The file

@Suite(.timeLimit(.minutes(1))) struct PasswordFileTests {
    @Test func aPasswordIsStoredReplacedAndRemoved() async throws {
        let place = try Place()
        let file = place.file, accounts = try Place.accounts(), user = geteuid()
        let (work, home) = (accounts[0], accounts[1])
        #expect(await answer(file, work) == .failure(.missing))
        #expect(try await file.states(of: accounts) == [.missing, .missing])
        #expect(try place.names() == [])

        try file.store("hunter2 \"é\\", for: work, owner: user)
        try file.store("hunter3", for: home, owner: user)
        #expect(await answer(file, work) == .success("hunter2 \"é\\"))
        #expect(await answer(file, home) == .success("hunter3"))
        // The same value sees the change, so nothing is kept.
        try file.store("hunter4", for: work, owner: user)
        #expect(await answer(file, work) == .success("hunter4"))
        #expect(await answer(file, home) == .success("hunter3"))
        #expect(try !place.text().contains("hunter2") && place.names() == ["passwords"])
        #expect(try FileManager.default.attributesOfItem(atPath: place.passwords)[.posixPermissions] as? Int == 0o600)

        #expect(try file.remove("work", owner: user) && !file.remove("work", owner: user) && !file.remove("other", owner: user))
        #expect(await answer(file, work) == .failure(.missing))
        #expect(await answer(file, home) == .success("hunter3"))
        #expect(try file.remove("home", owner: user) && !place.text().contains("hunter"))
        #expect(try await file.states(of: accounts) == [.missing, .missing])
    }

    /// Whoever can change the configuration can't have a password sent somewhere else.
    @Test func aPasswordIsOnlyForItsServersAndUser() async throws {
        let place = try Place()
        let accounts = try Place.accounts()
        for account in accounts { try place.file.store("hunter2", for: account, owner: geteuid()) }
        for other in [try Place.accounts(user: "you"), try Place.accounts(imap: "imap.example.org"), try Place.accounts(smtp: "smtp.example.org")] {
            #expect(await answer(place.file, other[0]) == .failure(.storedForOther))
            #expect(try await place.file.states(of: other) == [.storedForOther, .storedForOther])
        }
        #expect(await answer(place.file, try Place.accounts(port: 994)[0]) == .success("hunter2"))
        // Stored again, it is for the new one only.
        let new = try Place.accounts(imap: "imap.example.org")[0]
        try place.file.store("hunter3", for: new, owner: geteuid())
        #expect(await answer(place.file, new) == .success("hunter3"))
        #expect(await answer(place.file, accounts[0]) == .failure(.storedForOther))
        #expect(await answer(place.file, accounts[1]) == .success("hunter2"))
    }

    enum Flaw: CaseIterable { case groupCanRead, othersCanRead, link, secondName, pipe, folder, folderMode }

    @Test(arguments: Flaw.allCases) func aFileThatIsNotPrivateIsNotUsed(flaw: Flaw) async throws {
        let place = try Place()
        let accounts = try Place.accounts(), elsewhere = place.path + "/elsewhere"
        try place.file.store("hunter2", for: accounts[0], owner: geteuid())
        let text = try place.text()
        let expected: PasswordFile.Problem
        switch flaw {
        case .groupCanRead: (_, expected) = (try place.setMode(0o640, of: place.passwords), .openToOthers)
        case .othersCanRead: (_, expected) = (try place.setMode(0o604, of: place.passwords), .openToOthers)
        case .link:
            try FileManager.default.moveItem(atPath: place.passwords, toPath: elsewhere)
            try FileManager.default.createSymbolicLink(atPath: place.passwords, withDestinationPath: elsewhere)
            expected = .isLink
        case .secondName: (_, expected) = (try FileManager.default.linkItem(atPath: place.passwords, toPath: elsewhere), .openToOthers)
        case .pipe:
            try FileManager.default.removeItem(atPath: place.passwords)
            try #require(mkfifo(place.passwords, 0o600) == 0)
            expected = .notAFile
        case .folder:
            try FileManager.default.removeItem(atPath: place.passwords)
            try FileManager.default.createDirectory(atPath: place.passwords, withIntermediateDirectories: false)
            expected = .notAFile
        case .folderMode: (_, expected) = (try place.setMode(0o710, of: place.data), .folder(.openToOthers))
        }
        #expect(await answer(place.file, accounts[0]) == .failure(.notPrivate))
        #expect(await statesProblem(place.file, accounts) == expected)
        // It isn't repaired or replaced either.
        #expect(problem { () throws(PasswordFile.Problem) in try place.file.store("hunter3", for: accounts[1], owner: geteuid()) } == expected)
        #expect(problem { () throws(PasswordFile.Problem) in _ = try place.file.remove("work", owner: geteuid()) } == expected)
        #expect(try place.names() == ["passwords"])
        if flaw == .link || flaw == .secondName { #expect(try place.text(elsewhere) == text) }
    }

    #if canImport(Darwin)
    /// The mode doesn't show these.
    @Test(arguments: [true, false]) func accessControlLists(isFolder: Bool) async throws {
        let place = try Place()
        let account = try Place.accounts()[0]
        try place.file.store("hunter2", for: account, owner: geteuid())
        for (entry, expected) in [("deny:delete", .success("hunter2")), ("allow:read", .failure(.notPrivate))]
            as [(String, Result<String, PasswordProblem>)] {
            try setAccessList(entry, of: isFolder ? place.data : place.passwords)
            #expect(await answer(place.file, account) == expected)
        }
        #expect(await statesProblem(place.file, [account]) == (isFolder ? .folder(.openToOthers) : .openToOthers))
    }
    #endif

    @Test func aDamagedFileIsRefusedWithoutSayingWhatIsInIt() async throws {
        let place = try Place()
        let accounts = try Place.accounts()
        func entry(_ name: String = "work", _ rest: String = "") -> String {
            #"{"account":"\#(name)","user":"me","imap":"imap.example.com","smtp":"smtp.example.com","password":"hunter2"\#(rest)}"#
        }
        try place.write(#"{"version":1,"accounts":[\#(entry())]}"#)
        #expect(await answer(place.file, accounts[0]) == .success("hunter2"))
        for text in [
            "", "hunter2", "[]", "{}", #"{"version":2,"accounts":[\#(entry())]}"#, #"{"version":1,"accounts":{}}"#, #"{"version":1,"accounts":["hunter2"]}"#,
            #"{"version":1,"accounts":[\#(entry()),\#(entry())]}"#, #"{"version":1,"accounts":[\#(entry("work", #","hunter2":1"#))]}"#,
            #"{"version":1,"accounts":[\#(entry("work", #","password":"hunter3""#))]}"#, #"{"version":1,"accounts":[\#(entry())]"#,
            #"{"version":1,"accounts":[{"account":"work","password":"hunter2"}]}"#, #"{"version":1,"accounts":[],"hunter2":0}"#,
            #"{"version":1,"accounts":[{"account":"work","user":"me","imap":"imap.example.com","smtp":"smtp.example.com","password":2}]}"#,
        ] {
            try place.write(text)
            #expect(await answer(place.file, accounts[0]) == .failure(.damaged), "\(text)")
            let error = await statesProblem(place.file, accounts)
            #expect(error == .damaged && error?.description.contains("hunter") == false)
            #expect(problem { () throws(PasswordFile.Problem) in try place.file.store("hunter3", for: accounts[0], owner: geteuid()) } == .damaged)
            #expect(try place.text() == text)
        }
        try place.write(String(repeating: " ", count: ConfigurationFile.sizeLimit + 1))
        #expect(await statesProblem(place.file, accounts) == .tooLarge)
    }

    /// The disk is full, or something else fails, at each call in turn.
    @Test func aFailureLeavesTheOldFile() async throws {
        let place = try Place()
        let accounts = try Place.accounts(), calls = FakeRoot()
        try calls.give(place.data, to: mailUser)
        let file = PasswordFile(dataFolder: place.data, calls: calls, isForRoot: true)
        try file.store("hunter2", for: accounts[0], owner: mailUser)
        let old = try place.text()
        var seen: [FakeRoot.Call] = []
        for number in 0..<20 {
            calls.fail(after: number)
            let error = problem { () throws(PasswordFile.Problem) in try file.store(String(repeating: "x", count: 300), for: accounts[0], owner: mailUser) }
            guard let error, let call = calls.calls.last else { break }
            #expect(!error.description.contains("xxx"))
            #expect(try place.names() == ["passwords"])
            if case .uncertain = error { #expect(try place.text().contains("xxx")) } else { #expect(try place.text() == old) }
            seen.append(call)
        }
        // More than one piece, and the disk is asked before and after the new name.
        #expect(seen.first == .changeOwner && seen.count { $0 == .write } > 2 && seen.suffix(3) == [.forceToDisk, .rename, .forceToDisk], "\(seen)")
    }

    /// It may have a password in it, so also a command that changes nothing takes it away.
    @Test func whatACrashLeftIsRemoved() async throws {
        let place = try Place()
        let account = try Place.accounts()[0]
        try place.write("hunter2", to: place.data + "/passwords.new")
        #expect(await answer(place.file, account) == .failure(.missing))
        #expect(try !place.file.remove("work", owner: geteuid()))
        #expect(try place.names() == [])
        try place.write("hunter2", to: place.data + "/passwords.new")
        try place.file.store("hunter3", for: account, owner: geteuid())
        #expect(try place.names() == ["passwords"] && !place.text().contains("hunter2"))
    }

    @Test func twoCommandsDoNotMixUp() throws {
        let place = try Place()
        let account = try Place.accounts()[0]
        let folder = open(place.data, O_RDONLY)
        defer { close(folder) }
        try #require(flock(folder, LOCK_EX | LOCK_NB) == 0)
        #expect(problem { () throws(PasswordFile.Problem) in try place.file.store("hunter2", for: account, owner: geteuid()) } == .inUse)
        #expect(try place.names() == [])
    }

    /// Such as `serve`, which writes down a sign-in in the same folder.
    @Test func aCommandWaitsForAShortChange() async throws {
        let place = try Place()
        let account = try Place.accounts()[0]
        let folder = open(place.data, O_RDONLY)
        defer { close(folder) }
        try #require(flock(folder, LOCK_EX | LOCK_NB) == 0)
        async let other: Void = {
            try? await Task.sleep(for: .milliseconds(150))
            flock(folder, LOCK_UN)
        }()
        try await blocking { [file = place.file] in try file.store("hunter2", for: account, owner: geteuid()) }
        await other
        #expect(try place.names() == ["passwords"])
    }

    @Test func aPasswordIsNeverShown() throws {
        let stored = StoredPassword(account: "work", user: "me", imap: "i", smtp: "s", password: "hunter2")
        var dumped = ""
        dump([stored], to: &dumped)
        #expect(!"\(stored) \([stored]) \(String(reflecting: stored)) \(dumped)".contains("hunter2"))
        let place = try Place()
        for password in ["", "hunter2\n", "hunter2\0", String(repeating: "h", count: 1001)] {
            let error = problem { () throws(PasswordFile.Problem) in try place.file.store(password, for: try! Place.accounts()[0], owner: geteuid()) }
            #expect(error == .unusable && error?.description.contains("hunter") == false)
        }
        #expect(try place.names() == [])
    }
}

// MARK: As root

/// The person who runs `sudo` has an agent that can write wherever they can. Everything is a real file, but who owns it
/// is acted out.
@Suite(.timeLimit(.minutes(1))) struct PasswordSetupAsRootTests {
    private let place: Place
    private let root = FakeRoot()

    init() throws {
        place = try Place()
        try root.give(place.data, to: mailUser)
    }

    private func store(_ configuration: String? = nil, as calls: FakeRoot? = nil) async throws {
        let setup = try await PasswordSetup.open(configuration: configuration ?? place.configuration, calls: calls ?? root)
        try await setup.store("hunter2", for: "work")
    }

    private func refusal(_ configuration: String? = nil, as calls: FakeRoot? = nil) async throws -> String {
        let error = await #expect(throws: PasswordSetup.Problem.self) { try await store(configuration, as: calls) }
        #expect(try place.names().filter { $0.hasPrefix("passwords") } == [])
        return error?.description ?? ""
    }

    @Test func theFileBelongsToPhotonMailsUser() async throws {
        for _ in 0..<2 {
            try await store()
            #expect(try root.owner(of: place.passwords) == mailUser && place.text().contains("hunter2"))
            #expect(try FileManager.default.attributesOfItem(atPath: place.passwords)[.posixPermissions] as? Int == 0o600)
        }
        // Before there was anything in it.
        #expect(root.sizes == [0, 0])
        // The configuration may be PhotonMail's too.
        try root.give(place.configuration, to: mailUser)
        let setup = try await PasswordSetup.open(configuration: place.configuration, calls: root)
        #expect(try setup.destination(of: "work") == #"Account "work": logs in as "me" at imap.example.com and smtp.example.com."#)
        try await setup.remove("work")
        #expect(try root.owner(of: place.passwords) == mailUser && !place.text().contains("hunter2"))
        await #expect(throws: PasswordSetup.Problem.self) { try await setup.remove("work") }
    }

    /// As the install script makes them: both are root's, and only PhotonMail's group can read them.
    @Test func aConfigurationThatPhotonMailCannotChange() async throws {
        try place.setMode(0o750, of: place.path + "/etc")
        try place.setMode(0o640, of: place.configuration)
        try await store()
        #expect(try root.owner(of: place.passwords) == mailUser && place.text().contains("hunter2"))
        // The same as PhotonMail's user.
        let mail = FakeRoot(user: mailUser)
        try mail.give(place.data, to: mailUser)
        try mail.give(place.passwords, to: mailUser)
        #expect(try await PasswordSetup.open(configuration: place.configuration, calls: mail).destination(of: "work").contains("imap.example.com"))
    }

    /// The current folder of the person has a `photonmail.json` that an agent made.
    @Test func aConfigurationThatSomebodyElseCanMakeIsRefused() async throws {
        try root.give(place.path + "/etc", to: person)
        #expect(try await refusal().contains("/etc\" must belong to root"))
        try root.give(place.path + "/etc", to: mailUser)
        #expect(try await refusal().contains("/etc\" must belong to root"))
        try root.give(place.path + "/etc", to: 0)
        try root.give(place.configuration, to: person)
        #expect(try await refusal().contains("must belong to root or to the user that runs PhotonMail"))
        try root.give(place.configuration, to: 0)
        try place.setMode(0o666, of: place.configuration)
        #expect(try await refusal().contains("other users may write to the file"))
        try place.setMode(0o644, of: place.configuration)
        for mode in [0o775, 0o757, 0o1777] {
            try place.setMode(mode, of: place.path + "/etc")
            #expect(try await refusal().contains("can be changed by others than root"))
        }
        try place.setMode(0o755, of: place.path + "/etc")
        try await store()
    }

    /// Whoever owns a folder further up can put another in the place of all below it.
    @Test func everyFolderAboveCounts() async throws {
        try root.give(place.path, to: person)
        #expect(try await refusal().contains("must belong to root"))
        try root.give(place.path, to: 0)
        try place.setMode(0o777, of: place.path)
        #expect(try await refusal().contains("can be changed by others than root"))
        try place.setMode(0o755, of: place.path)
        #if canImport(Darwin)
        for (entry, isFine) in [("deny:delete", true), ("allow:append", false)] {
            try setAccessList(entry, of: place.path)
            if isFine {
                try await store()
                try FileManager.default.removeItem(atPath: place.passwords)
            } else { #expect(try await refusal().contains("can be changed by others than root")) }
        }
        #endif
    }

    /// The same for the folder of the data alone, with a configuration that is fine.
    @Test func theWayToTheDataFolder() async throws {
        let other = place.path + "/other"
        try FileManager.default.createDirectory(atPath: other + "/data", withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try root.give(other + "/data", to: mailUser)
        try place.writeConfiguration(dataFolder: other + "/data")
        try root.give(other, to: person)
        #expect(try await refusal().contains("/other\" must belong to root"))
        try root.give(other, to: 0)
        try await store()
        #expect(try place.text(other + "/data/passwords").contains("hunter2"))
        try place.setMode(0o750, of: other + "/data")
        #expect(try await refusal().contains("other users have access to the folder"))
    }

    @Test func noLinkIsFollowed() async throws {
        let link = place.path + "/link"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: place.path + "/etc")
        #expect(try await refusal(link + "/c.json").contains("/link\" is a symbolic link"))
        try FileManager.default.removeItem(atPath: link)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: place.configuration)
        #expect(try await refusal(link).contains("symbolic link"))
        try FileManager.default.removeItem(atPath: link)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: place.data)
        try place.writeConfiguration(dataFolder: link)
        #expect(try await refusal().contains("/link\" is a symbolic link"))
        #expect(root.calls == [])
    }

    /// Of the file itself and of the new one. What they lead to stays as it is.
    @Test func linksInTheDataFolder() async throws {
        let target = place.path + "/target"
        try place.write("precious", to: target)
        try FileManager.default.createSymbolicLink(atPath: place.data + "/passwords.new", withDestinationPath: target)
        try await store()
        #expect(try place.names() == ["passwords"] && place.text(target) == "precious" && root.owner(of: target) == 0)

        try FileManager.default.removeItem(atPath: place.passwords)
        try FileManager.default.createSymbolicLink(atPath: place.passwords, withDestinationPath: target)
        await #expect(throws: PasswordSetup.Problem.self) { try await store() }
        try FileManager.default.removeItem(atPath: place.passwords)
        // A second name of a file that isn't PhotonMail's.
        try FileManager.default.linkItem(atPath: target, toPath: place.passwords)
        await #expect(throws: PasswordSetup.Problem.self) { try await store() }
        #expect(try place.text(target) == "precious" && root.owner(of: target) == 0)
    }

    /// Its owner can read it whatever its mode is, so PhotonMail doesn't use it either.
    @Test func aFileOfSomebodyElseIsRefused() async throws {
        try await store()
        let account = try Place.accounts()[0], text = try place.text()
        for user in [person, 0] {
            try root.give(place.passwords, to: user)
            await #expect { try await store() } throws: { "\($0)".contains("must belong to the same user as its folder") }
            #expect(await answer(PasswordFile(dataFolder: place.data, calls: root, isForRoot: true), account) == .failure(.notPrivate))
            #expect(try place.text() == text && place.names() == ["passwords"])
        }
    }

    /// Then an agent of this person could read the file.
    @Test func aDataFolderOfThePersonIsRefused() async throws {
        try root.give(place.data, to: person)
        #expect(try await refusal().contains("belongs to you"))
        // Everything belongs to root: PhotonMail runs as root.
        try root.give(place.data, to: 0)
        try await store(as: root)
        #expect(try root.owner(of: place.passwords) == 0)
    }

    /// The password is typed after everything was checked, and that takes time.
    @Test func everythingIsCheckedAgainAfterThePasswordWasTyped() async throws {
        let setup = try await PasswordSetup.open(configuration: place.configuration, calls: root)
        try root.give(place.data, to: 4343)
        await #expect { try await setup.store("hunter2", for: "work") } throws: { "\($0)".contains("changed meanwhile") }
        try root.give(place.data, to: mailUser)
        try root.give(place.path, to: person)
        await #expect { try await setup.store("hunter2", for: "work") } throws: { "\($0)".contains("must belong to root") }
        #expect(try place.names() == [])
    }

    @Test func anUnknownAccountIsNotRepeated() async throws {
        let setup = try await PasswordSetup.open(configuration: place.configuration, calls: root)
        await #expect { try await setup.store("hunter2", for: "hunter3") } throws: { error in
            "\(error)".contains(#"It has "work", "home""#) && !"\(error)".contains("hunter")
        }
    }
}
