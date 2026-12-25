import AuditLog
import Foundation
import HTTPCore
import HTTPTestSupport
import IMAP
import MailTransport
import MailCore
import MailTestSupport
import Policy
import Synchronization
import Testing
@testable import PhotonMail

/// A word in everything that the fake server says by itself. It must never get to an agent.
let serverWords = "SERVERWORDS"

/// The time in these tests: 2026-12-24 00:28 UTC.
let testNow: Int64 = 1_798_072_080

struct FakeMail: Sendable {
    var uid: UInt32
    /// Header lines, with LF.
    var header: String
    var text = "Hello"
    var isHTML = false
    /// The content of a PDF, if there is one. It is part 2.
    var file: [UInt8]?
    var fileName = "plan.pdf"
    var received: Int64? = testNow - 3600
    var flags = #"\Seen $"# + serverWords

    private static let boundary = "=_b"
    var encodedFile: String { Data(file ?? []).base64EncodedString() }

    private var textType: String { isHTML ? "text/html" : "text/plain" }

    var headerBytes: [UInt8] {
        let type = file == nil ? "\(textType); charset=utf-8" : "multipart/mixed; boundary=\"\(Self.boundary)\""
        return Array("\(header)\nContent-Type: \(type)\n\n".replacing("\n", with: "\r\n").utf8)
    }

    var bytes: [UInt8] {
        let body = file == nil ? text : """
            --\(Self.boundary)
            Content-Type: \(textType); charset=utf-8

            \(text)
            --\(Self.boundary)
            Content-Type: application/pdf; name="\(fileName)"
            Content-Disposition: attachment; filename="\(fileName)"
            Content-Transfer-Encoding: base64

            \(encodedFile)
            --\(Self.boundary)--

            """
        return headerBytes + Array(body.replacing("\n", with: "\r\n").utf8)
    }

    var structure: String {
        let part = #"("TEXT" "\#(isHTML ? "HTML" : "PLAIN")" ("CHARSET" "utf-8") NIL NIL "8BIT" \#(text.utf8.count) 1)"#
        guard file != nil else { return part }
        return #"(\#(part)("APPLICATION" "PDF" ("NAME" "\#(fileName)") NIL NIL "BASE64" \#(encodedFile.utf8.count) NIL "#
            + #"("ATTACHMENT" ("FILENAME" "\#(fileName)"))) "MIXED")"#
    }

    var date: String {
        guard let received else { return "NIL" }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "dd-MMM-yyyy HH:mm:ss Z"
        return "\"\(format.string(from: Date(timeIntervalSince1970: TimeInterval(received))))\""
    }
}

/// An IMAP server in memory with just the commands that reading and changing need.
///
/// The folders `Sent`, `Trash`, `Spam` and `Drafts` are marked for their use, and other marks can be given.
///
/// A search finds every message, whatever was asked for, except for its `UID` range. It opens
/// connections itself, so it is also the mailbox's connector.
final class FakeMailbox: MailConnector {
    enum Fault: Sendable {
        /// Instead of the normal answer.
        case reply(String)
        case bye
        /// Never answers, and waits for the client to close the connection.
        case hang
        /// Does what was asked for, and ends the connection instead of saying so.
        case dropAfter
        /// Answers after ``release()``.
        case hold
        /// These bytes for part 2, whatever its size was said to be.
        case content([UInt8])
        /// This message instead of the one asked for.
        case mail(FakeMail)
    }

    private struct State {
        var folders: [String: [FakeMail]]
        var commands: [String] = []
        var connections = 0
        var fault: @Sendable (String) -> Fault? = { _ in nil }
        /// Each draft that was saved, whole.
        var drafts: [String] = []
        var uses = ["Sent": #"\Sent"#, "Trash": #"\Trash"#, "Spam": #"\Junk"#, "Drafts": #"\Drafts"#]
        var capabilities = "MOVE UIDPLUS"
        var uidValidity = FakeMailbox.uidValidity
        /// Connections in `IDLE`, with the folder that each waits for.
        var idlers: [Int: (folder: String, signal: BoundedAsyncQueue<Signal>)] = [:]
        var lastIdler = 0
    }

    private enum Signal { case changed, drop }

    static let uidValidity: UInt32 = 7
    private let state: Mutex<State>
    private let accepted = BoundedAsyncQueue<TestConnection>(capacity: 100)
    private let gate = BoundedAsyncQueue<Void>(capacity: 10)

    init(_ folders: [String: [FakeMail]]) { state = Mutex(State(folders: folders)) }

    /// Every command so far, without tags and logins.
    var commands: [String] { state.withLock { $0.commands } }
    /// The commands that change something, or would.
    var changes: [String] { commands.filter { command in ["UID STORE", "UID MOVE", "APPEND"].contains { command.hasPrefix($0) } } }
    var drafts: [String] { state.withLock { $0.drafts } }
    func mail(in folder: String) -> [FakeMail] { state.withLock { $0.folders[folder] ?? [] } }
    func setUses(_ uses: [String: String]) { state.withLock { $0.uses = uses } }
    func setCapabilities(_ capabilities: String) { state.withLock { $0.capabilities = capabilities } }
    var connections: Int { state.withLock { $0.connections } }
    /// The commands since the last call.
    func takeCommands() -> [String] {
        state.withLock { state in
            defer { state.commands = [] }
            return state.commands
        }
    }
    func setFault(_ fault: @escaping @Sendable (String) -> Fault?) { state.withLock { $0.fault = fault } }
    func set(_ mail: [FakeMail], in folder: String) { state.withLock { $0.folders[folder] = mail } }
    /// The folders that connections wait for with `IDLE` now.
    var idling: [String] { state.withLock { $0.idlers.values.map(\.folder).sorted() } }
    /// Adds a message, and tells who waits for the folder.
    func deliver(_ mail: FakeMail..., in folder: String = "INBOX") { deliver(mail, in: folder) }
    func deliver(_ mail: [FakeMail], in folder: String = "INBOX") {
        state.withLock { state in
            state.folders[folder, default: []] += mail
            for idler in state.idlers.values where idler.folder == folder { _ = idler.signal.trySend(.changed) }
        }
    }
    /// Breaks every connection that is in `IDLE`.
    func dropIdlers() { state.withLock { for idler in $0.idlers.values { _ = idler.signal.trySend(.drop) } } }
    func setUIDValidity(_ value: UInt32) { state.withLock { $0.uidValidity = value } }
    func release() { _ = gate.trySend(()) }
    func stop() { accepted.finish() }

    func waitForCommand(_ part: String) async throws {
        while !commands.contains(where: { $0.contains(part) }) { try await pause() }
    }

    func connect() async throws -> TestConnection.Client {
        let connection = TestConnection()
        state.withLock { $0.connections += 1 }
        _ = accepted.trySend(connection)
        return connection.client
    }

    /// Serves until ``stop()``, and then until every client has closed its connection.
    func run() async {
        await withDiscardingTaskGroup { group in
            while let connection = await accepted.next() {
                group.addTask {
                    // Clients may break off at any time.
                    try? await self.serve(connection.server)
                    await connection.server.close(.normal)
                }
            }
        }
    }

    private func serve(_ transport: InMemoryTransport) async throws {
        func send(_ text: String) async throws { try await transport.send(ByteBuffer(bytes: Array((text + "\r\n").utf8)), endOfStream: false) }
        var reader = WireReader(limits: .init(lineLength: 1 << 16, blockSize: 1 << 20))
        var open: [FakeMail] = []
        var openName = ""
        try await send("* OK [CAPABILITY IMAP4rev1 SASL-IR AUTH=PLAIN] \(serverWords)")
        while true {
            guard let next = try reader.nextLine() else {
                let count = try await reader.fill { buffer, room in try await transport.receive(into: &buffer, maxLength: room) }
                if count == 0 { return }
                continue
            }
            let line = next.bytes.string(in: reader.buffer).split(separator: " ", maxSplits: 1).map(String.init)
            guard line.count == 2 else { return }
            let (tag, command) = (line[0], line[1])
            let fault = state.withLock { state in
                if !command.hasPrefix("AUTHENTICATE") { state.commands.append(command) }
                return state.fault(command)
            }
            var content: [UInt8]?
            var other: FakeMail?
            switch fault {
            case nil: break
            case .reply(let text):
                try await send("* NO \(serverWords)")
                try await send("\(tag) \(text) \(serverWords)")
                continue
            case .bye:
                try await send("* BYE \(serverWords)")
                return
            case .hang: continue
            case .dropAfter:
                if command.hasPrefix("APPEND ") {
                    try await send("+ go")
                    try await receiveDraft(command, &reader, transport)
                } else {
                    _ = change(command, in: openName)
                }
                await transport.close(.abort)
                return
            case .hold: _ = await gate.next()
            case .content(let bytes): content = bytes
            case .mail(let mail): other = mail
            }

            if command.hasPrefix("AUTHENTICATE") {
                try await send("\(tag) OK [CAPABILITY IMAP4rev1 ESEARCH \(state.withLock { $0.capabilities }) X-\(serverWords)] \(serverWords)")
                continue
            } else if command.hasPrefix("LIST") {
                let (names, uses) = state.withLock { ($0.folders.keys.sorted(), $0.uses) }
                for name in names { try await send("* LIST (\(uses[name] ?? #"\X"# + serverWords)) \"/\" \"\(name)\"") }
                try await send(#"* LIST (\Noselect) "/" ""# + serverWords + "\"")
            } else if command.hasPrefix("EXAMINE ") || command.hasPrefix("SELECT ") {
                let name = String(command.split(separator: " ", maxSplits: 1)[1].dropFirst().dropLast())
                guard let folder = state.withLock({ $0.folders[name] }) else {
                    try await send("\(tag) NO [NONEXISTENT] \(serverWords)")
                    continue
                }
                (open, openName) = (folder, name)
                try await send("* \(open.count) EXISTS")
                try await send("* OK [UIDVALIDITY \(state.withLock { $0.uidValidity })] \(serverWords)")
            } else if command == "NOOP" {
                let count = open.count
                open = mail(in: openName)
                if open.count != count { try await send("* \(open.count) EXISTS") }
            } else if command == "IDLE" {
                try await send("+ \(serverWords)")
                try await idle(openName, open.count, &reader, transport)
                open = mail(in: openName)
            } else if command.hasPrefix("UID SEARCH") {
                let highest = command.firstRange(of: "UID 1:").flatMap { UInt32(command[$0.upperBound...].prefix { $0.isNumber }) } ?? .max
                let found = open.map(\.uid).filter { $0 <= highest }
                try await send("* ESEARCH (TAG \"\(tag)\") UID COUNT \(found.count)"
                    + (found.isEmpty ? "" : " ALL " + found.map(String.init).joined(separator: ",")))
            } else if command.hasPrefix("APPEND ") {
                try await send("+ go")
                try await receiveDraft(command, &reader, transport)
                try await send("\(tag) OK [APPENDUID \(Self.uidValidity) 1] \(serverWords)")
                continue
            } else if let answers = change(command, in: openName) {
                for answer in answers { try await send(answer) }
                open = mail(in: openName)
            } else if command.hasPrefix("UID FETCH "), command.hasSuffix(" (UID FLAGS)") {
                let uids = Self.uids(command.split(separator: " ")[2])
                for mail in open where uids.contains(where: { $0.contains(mail.uid) }) { try await send("* 1 FETCH (UID \(mail.uid) FLAGS (\(mail.flags)))") }
            } else if command.hasPrefix("UID FETCH ") {
                let uids = Self.uids(command.split(separator: " ")[2])
                for mail in open where uids.contains(where: { $0.contains(mail.uid) }) {
                    for piece in Self.answer(command, other ?? mail, content) { try await transport.send(ByteBuffer(bytes: piece), endOfStream: false) }
                }
            }
            try await send("* OK \(serverWords)")
            try await send("\(tag) OK \(serverWords)")
        }
    }

    /// Waits for `DONE`, and says meanwhile when the folder changes.
    private func idle(_ folder: String, _ count: Int, _ reader: inout WireReader, _ transport: InMemoryTransport) async throws {
        let signal = BoundedAsyncQueue<Signal>(capacity: 100)
        let number = state.withLock { state in
            state.lastIdler += 1
            state.idlers[state.lastIdler] = (folder, signal)
            if state.folders[folder]?.count != count { _ = signal.trySend(.changed) }
            return state.lastIdler
        }
        defer { state.withLock { $0.idlers[number] = nil } }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                while let next = await signal.next() {
                    if next == .drop { return await transport.close(.abort) }
                    try await transport.send(ByteBuffer(bytes: Array("* \(self.mail(in: folder).count) EXISTS\r\n".utf8)), endOfStream: false)
                }
            }
            defer { group.cancelAll() }
            while true {
                if let line = try reader.nextLine() {
                    guard line.bytes.string(in: reader.buffer) == "DONE" else { throw CancellationError() }
                    return
                }
                let count = try await reader.fill { buffer, room in try await transport.receive(into: &buffer, maxLength: room) }
                if count == 0 { throw CancellationError() }
            }
        }
    }

    /// Does what a command asks for, and returns the answers before its last. `nil` if it changes nothing.
    private func change(_ command: String, in folder: String) -> [String]? {
        let words = command.split(separator: " ", maxSplits: 3).map(String.init)
        guard words.count == 4, let uid = UInt32(words[2]) else { return nil }
        return state.withLock { state in
            guard let index = state.folders[folder]?.firstIndex(where: { $0.uid == uid }) else { return nil }
            if command.hasPrefix("UID STORE") {
                let flag = words[3].split(separator: "(")[1].dropLast()
                var flags = state.folders[folder]![index].flags.split(separator: " ").filter { $0.lowercased() != flag.lowercased() }
                if words[3].hasPrefix("+") { flags.append(flag) }
                state.folders[folder]![index].flags = flags.joined(separator: " ")
                return ["* 1 FETCH (UID \(uid) FLAGS (\(flags.joined(separator: " "))))"]
            }
            let destination = String(words[3].dropFirst().dropLast())
            guard command.hasPrefix("UID MOVE"), state.folders[destination] != nil else { return nil }
            var mail = state.folders[folder]!.remove(at: index)
            mail.uid = (state.folders[destination]!.map(\.uid).max() ?? 0) + 1
            state.folders[destination]!.append(mail)
            return ["* OK [COPYUID \(Self.uidValidity) \(uid) \(mail.uid)] \(serverWords)", "* 1 EXPUNGE"]
        }
    }

    private func receiveDraft(_ command: String, _ reader: inout WireReader, _ transport: InMemoryTransport) async throws {
        var left = Int(command.split(separator: "{")[1].dropLast())!
        try reader.beginBlock(size: left)
        var bytes: [UInt8] = []
        while left > 0 {
            if let piece = reader.nextBlockPiece() {
                bytes += (piece.offset..<piece.endOffset).map { reader.buffer.byte(at: $0) }
                left -= piece.length
                continue
            }
            let count = try await reader.fill { buffer, room in try await transport.receive(into: &buffer, maxLength: room) }
            if count == 0 { throw CancellationError() }
        }
        // The empty rest of the command's line.
        while try reader.nextLine() == nil {
            let count = try await reader.fill { buffer, room in try await transport.receive(into: &buffer, maxLength: room) }
            if count == 0 { throw CancellationError() }
        }
        state.withLock { $0.drafts.append(String(decoding: bytes, as: UTF8.self)) }
    }

    private static func uids(_ text: some StringProtocol) -> [ClosedRange<UInt32>] {
        text.split(separator: ",").map { range in
            let ends = range.split(separator: ":").compactMap { UInt32($0) }
            return ends[0]...ends[ends.count - 1]
        }
    }

    private static func answer(_ command: String, _ mail: FakeMail, _ content: [UInt8]?) -> [[UInt8]] {
        func literal(_ name: String, _ bytes: [UInt8]) -> [[UInt8]] { [Array(" BODY\(name) {\(bytes.count)}\r\n".utf8), bytes] }
        var pieces = [Array("* 1 FETCH (UID \(mail.uid)".utf8)]
        if command.hasSuffix("(UID BODY.PEEK[2])") {
            pieces += literal("[2]", content ?? Array(mail.encodedFile.utf8))
        } else {
            let whole = mail.bytes
            pieces.append(Array(" FLAGS (\(mail.flags)) INTERNALDATE \(mail.date) RFC822.SIZE \(whole.count)".utf8))
            if command.contains("BODYSTRUCTURE") { pieces.append(Array(" BODYSTRUCTURE \(mail.structure)".utf8)) }
            if command.contains("BODY.PEEK[]") { pieces += literal("[]<0>", Array(whole.prefix(512 * 1024))) }
            if command.contains("HEADER.FIELDS") { pieces += literal("[HEADER.FIELDS (From)]", mail.headerBytes) }
            if command.contains(".MIME]") {
                pieces += mail.file == nil ? [Array(" BODY[9.MIME] NIL".utf8)]
                    : literal("[2.MIME]", Array("Content-Type: application/pdf\r\nContent-Transfer-Encoding: base64\r\n\r\n".utf8))
            }
        }
        return pieces + [Array(")\r\n".utf8)]
    }
}

typealias TestReadingWorker = ReadingWorker<FakeMailbox, ManualClock>

/// A worker with a running mailbox and a real audit log in `$TMPDIR`.
struct ReadingFixture: Sendable {
    final class Roles: Sendable {
        private let roles: Mutex<[AgentID: Role]>
        /// Called before each lookup.
        let onLookup = Mutex<(@Sendable () -> Void)?>(nil)
        init(_ roles: [AgentID: Role]) { self.roles = Mutex(roles) }
        subscript(agent: AgentID) -> Role? {
            get {
                onLookup.withLock { $0 }?()
                return roles.withLock { $0[agent] }
            }
            set { roles.withLock { $0[agent] = newValue } }
        }
    }

    let server: FakeMailbox
    let clock = ManualClock()
    let roles: Roles
    let worker: TestReadingWorker
    let logFolder: String

    /// - Parameter role: that of `alice`.
    static func run(
        _ folders: [String: [FakeMail]], role: Role?, limits: ReadingLimits = ReadingLimits(),
        _ body: (ReadingFixture) async throws -> Void
    ) async throws {
        let server = FakeMailbox(folders)
        let path = FileManager.default.temporaryDirectory.path + "/reading-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(atPath: path) }
        let fixture = try ReadingFixture(server: server, role: role, limits: limits, logFolder: path)
        let (mailbox, log) = (fixture.mailbox, fixture.log)
        let serving = Task { await server.run() }
        let reading = Task { await mailbox.run() }
        let logging = Task { await log.run() }
        let result: Result<Void, any Error>
        do { result = .success(try await body(fixture)) } catch { result = .failure(error) }
        reading.cancel()
        await reading.value
        server.stop()
        await serving.value
        logging.cancel()
        await logging.value
        try result.get()
    }

    private let mailbox: IMAP.Mailbox<FakeMailbox, ManualClock>
    private let log: AuditLog

    private init(server: FakeMailbox, role: Role?, limits: ReadingLimits, logFolder: String) throws {
        self.server = server
        self.logFolder = logFolder
        roles = Roles(role.map { [alice.id: $0] } ?? [:])
        mailbox = IMAP.Mailbox(connector: server, clock: clock) { try Credentials(user: "ann@example.com", password: "secret") }
        log = AuditLog(folder: logFolder)
        worker = ReadingWorker(
            account: try AccountName("work"), sender: try OutgoingMailbox(address: "ann@example.com"), mailbox: mailbox, log: log, limits: limits,
            now: { testNow }
        ) { [roles] in roles[$0.id] }
    }

    func perform(_ command: ReadingCommand, for agent: Agent = alice) async -> Result<ReadingReply, MailWorkError> {
        do throws(MailWorkError) { return .success(try await worker.perform(command, as: .random(), for: agent)) } catch { return .failure(error) }
    }

    /// From now on nothing can be recorded.
    func breakLog() throws { try FileManager.default.removeItem(atPath: logFolder) }

    /// The records so far, as "action result reason".
    func records() throws -> [String] {
        try lines().map { line in
            let values = ["action", "result", "reason"].compactMap { line[$0] as? String }
            return values.joined(separator: " ")
        }
    }

    func lines() throws -> [[String: Any]] {
        guard let data = FileManager.default.contents(atPath: logFolder + "/audit.jsonl") else { return [] }
        return try data.split(separator: 0x0A).map { try #require(try JSONSerialization.jsonObject(with: $0) as? [String: Any]) }
    }
}

// MARK: Values

func folder(_ name: String) -> Policy.FolderName { try! Policy.FolderName(name) }

func reference(_ uid: UInt32, in name: String = "INBOX", uidValidity: UInt32 = FakeMailbox.uidValidity) -> MailReference {
    MailReference(folder: folder(name), uidValidity: uidValidity, uid: uid)
}

/// A role that sees everything in the account, except as given.
func makeRole(
    _ actions: Set<Policy.Action> = [.headers, .read, .attachments], folders: Role.Folders = .any, people: [String]? = nil,
    age: Role.Age = .any, account: String = "work", sending: SendLimits? = nil
) throws -> Role {
    let group = try people.map { [try PeopleGroup(name: "Boat Project", members: $0.map { address throws(RoleError) in try .address(address) })] }
    return try Role(
        name: "test", account: try AccountName(account), actions: actions, folders: folders, people: group.map { .only($0) } ?? .anyone, age: age,
        sending: sending)
}

/// Every text and all content anywhere in a value.
func texts(in value: Any) -> [String] {
    switch value {
    case let text as String: [text]
    case let bytes as ByteBuffer: [bytes.readableView.string(in: bytes)]
    case let name as Policy.FolderName: [name.description]
    default: Mirror(reflecting: value).children.flatMap { texts(in: $0.value) }
    }
}
