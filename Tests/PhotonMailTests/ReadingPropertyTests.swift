import MailCore
import MailTestSupport
import Policy
import Testing
@testable import PhotonMail

/// Repeats the same numbers for the same seed.
private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}

/// Random roles on random mail. What decides is the role and the facts that the mail was made from, not
/// what the worker made of its header.
@Suite(.timeLimit(.minutes(5))) struct ReadingPropertyTests {
    static let people = ["ann@example.com", "bob@example.com", "eve@example.net", "Work@example.com"]
    static let folders = ["INBOX", "Work", "Other"]

    struct Message {
        let mail: FakeMail
        let facts: MessageFacts
        var reference: MailReference { PhotonMailTests.reference(mail.uid, in: facts.folder.description) }
    }

    /// A header field in one of several spellings, and what it is worth.
    private static func field(_ name: String, _ random: inout SeededGenerator) -> (String, AddressField) {
        func list(_ addresses: [String]) -> AddressField {
            let text = addresses.joined(separator: ", ")
            return AddressField([Array(text.utf8).withUnsafeBufferPointer { AddressList(parsing: $0.span) }])
        }
        let (first, second) = (people.randomElement(using: &random)!, people.randomElement(using: &random)!)
        return switch Int.random(in: 0..<10, using: &random) {
        case 0: ("", AddressField([]))
        case 1: ("\(name): \(first), \(second)\n", list([first, second]))
        case 2: ("\(name): Friends: \(first),\n \(second);\n", list([first, second]))
        case 3: ("\(name): \"\(second)\" <\(first)>\n", list([first]))
        // From here on, other software may read something else.
        case 4: ("\(name): \(first)\n\(name): \(second)\n", .unreadable)
        case 5: ("\(name): \(second) <\(first)>\n", .unreadable)
        case 6: ("\(name) : \(first)\n", .unreadable)
        default: ("\(name): \(first)\n", list([first]))
        }
    }

    private static func message(_ uid: UInt32, in name: String, _ random: inout SeededGenerator) throws -> Message {
        let (from, to, cc) = (field("From", &random), field("To", &random), field("Cc", &random))
        let ages: [Int64?] = [nil, 10, 1000, 86_400, 86_401, 900_000, -80_000, -86_400, -90_000]
        let received = ages.randomElement(using: &random)!.map { testNow - $0 }
        let mail = FakeMail(
            uid: uid, header: from.0 + to.0 + cc.0 + "Subject: subject-\(name)-\(uid)", text: "text-\(name)-\(uid)", file: Array("file-\(name)-\(uid)".utf8),
            fileName: "name-\(name)-\(uid).pdf", received: received)
        return Message(mail: mail, facts: MessageFacts(
            account: try AccountName("work"), folder: folder(name), from: from.1, to: to.1, cc: cc.1, received: received))
    }

    private static func role(_ random: inout SeededGenerator) throws -> Role {
        let actions = ([.headers, .read, .attachments, .label] as [Policy.Action]).filter { _ in Int.random(in: 0..<4, using: &random) > 0 }
        let names = folders.filter { _ in Bool.random(using: &random) }.map(folder)
        return try makeRole(
            Set(actions), folders: Bool.random(using: &random) ? .any : .only(Set(names)),
            people: Int.random(in: 0..<4, using: &random) == 0 ? nil : people.filter { _ in Int.random(in: 0..<3, using: &random) == 0 },
            age: Bool.random(using: &random) ? .any : .atMost(seconds: [100, 86_400, 1_000_000].randomElement(using: &random)!))
    }

    /// The outcome of every command, for every message and some that don't exist.
    private static func outcomes(
        of messages: [Message], asking references: [MailReference], _ role: Role
    ) async throws -> [(ReadingCommand, Result<ReadingReply, MailWorkError>)] {
        let mail = Dictionary(uniqueKeysWithValues: folders.map { name in (name, messages.filter { $0.facts.folder == folder(name) }.map(\.mail)) })
        var outcomes: [(ReadingCommand, Result<ReadingReply, MailWorkError>)] = []
        try await ReadingFixture.run(mail, role: role) { fixture in
            var commands: [ReadingCommand] = [.folders]
            for name in folders {
                for limit in [1, 3, 50] { commands.append(.search(try SearchRequest(in: folder(name), limit: limit))) }
            }
            for reference in references {
                commands += [.header(reference), .text(reference), .attachments(of: reference), .attachment([2], of: reference)]
                commands.append(.change(.setFlag(.flagged, true, on: reference)))
            }
            for command in commands { outcomes.append((command, await fixture.perform(command))) }
            // A change that was made has two records, and only those reach the server.
            let changed = outcomes.count { !$0.0.isRead && (try? $0.1.get()) != nil }
            let count = try fixture.records().count
            #expect(count == commands.count + changed)
            #expect(fixture.server.changes.count == changed)
        }
        return outcomes
    }

    @Test(arguments: 1...30 as ClosedRange<UInt64>) func repliesOnlyHoldWhatTheRoleSees(_ seed: UInt64) async throws {
        var random = SeededGenerator(state: seed)
        let role = try Self.role(&random)
        var messages: [Message] = []
        for name in Self.folders {
            for uid in 1...8 as ClosedRange<UInt32> { messages.append(try Self.message(uid, in: name, &random)) }
        }
        func allows(_ request: MessageRequest, _ message: Message) -> Bool { role.decide(request, on: message.facts, now: testNow) == .allowed }

        let references = messages.map(\.reference) + [reference(99), reference(1, in: "Missing")]
        let all = try await Self.outcomes(of: messages, asking: references, role)
        for (command, outcome) in all {
            // Everything has the name of its message in it, so text from any other shows up.
            let shown = texts(in: outcome).joined(separator: "\n")
            for message in messages {
                let id = "-\(message.facts.folder)-\(message.mail.uid)"
                func contains(_ kind: String) -> Bool { shown.contains(kind + id) }
                if contains("subject") { #expect(allows(.headers, message)) }
                if contains("text") { #expect(allows(.read, message)) }
                if contains("file") || contains("name") { #expect(allows(.attachments, message)) }
            }
            // And what the role does see isn't kept from it.
            let expected: Bool? = switch command {
            case .header(let reference): messages.first { $0.reference == reference }.map { allows(.headers, $0) }
            case .text(let reference): messages.first { $0.reference == reference }.map { allows(.read, $0) }
            case .attachments(let reference), .attachment(_, let reference): messages.first { $0.reference == reference }.map { allows(.attachments, $0) }
            case .change(.setFlag(_, _, let reference)): messages.first { $0.reference == reference }.map { allows(.label, $0) }
            case .folders, .search, .change, .submit, .submissions, .cancelSubmission, .watch: nil
            }
            if let expected { #expect(((try? outcome.get()) != nil) == expected, "\(command)") }
            if case .search(let request) = command, case .success(.search(let results)) = outcome {
                let visible = messages.filter { $0.facts.folder == request.folder && allows(.headers, $0) }.map(\.reference.uid).sorted(by: >)
                #expect(results.messages.map(\.reference.uid) == Array(visible.prefix(request.limit)))
                #expect((results.next != nil) == (visible.count >= request.limit))
            }
        }

        // If the hidden mail had never been there, every answer would be the same.
        let actions = [MessageRequest.headers, .read, .attachments, .label].filter { role.actions.contains($0.action) }
        let seen = messages.filter { message in actions.contains { allows($0, message) } }
        let without = try await Self.outcomes(of: seen, asking: references, role)
        for (before, after) in zip(all, without) { #expect(before.1 == after.1, "\(before.0)") }
    }
}
