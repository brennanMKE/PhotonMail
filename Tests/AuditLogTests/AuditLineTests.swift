@testable import AuditLog
import Foundation
import MailCore
import Testing

@Suite struct AuditLineTests {
    private func text(_ record: AuditRecord) throws -> String {
        let line = try record.line()
        return try #require(String(validating: line, as: UTF8.self))
    }

    private func fields(_ record: AuditRecord) throws -> [String: Any] {
        let line = try record.line()
        return try #require(try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any])
    }

    @Test func fieldsHaveAFixedOrder() throws {
        let line = try text(try makeRecord(result: .refused(.tooOld)))
        #expect(line == #"{"time":"2026-12-24T00:28:00Z","agent":"support","account":"work","action":"read","folder":"INBOX","uidValidity":7,"uid":42,"result":"refused","reason":"tooOld"}"# + "\n")
    }

    @Test func fieldsWithoutAValueAreNull() throws {
        let record = AuditRecord(
            time: 0, agent: try .init("a"), account: try .init("b"), action: .folders, subject: .account, result: .done)
        let line = try text(record)
        #expect(line == #"{"time":"1970-01-01T00:00:00Z","agent":"a","account":"b","action":"folders","folder":null,"uidValidity":null,"uid":null,"result":"done","reason":null}"# + "\n")
    }

    @Test func onlySendingHasRecipientsAndMustReachTheDisk() throws {
        let people = [try address("ann@example.com"), try address("\"a \\\" b\"@example.com")]
        let send = try makeRecord(action: .send(to: people), result: .refused(.recipientNotAllowed(position: 1)))
        let line = try text(send)
        #expect(line.hasSuffix(#""reason":"recipientNotAllowed:1","recipients":["ann@example.com","\"a \\\" b\"@example.com"],"recipientCount":2}"# + "\n"))
        #expect(send.mustReachDisk)
        for action: AuditRecord.Action in [.folders, .search, .headers, .read, .attachments, .label, .move(to: try .init("Boat")), .trash, .draft, .watch, .notify] {
            let record = try makeRecord(action: action)
            let line = try text(record)
            #expect(!line.contains("recipient"))
            #expect(!record.mustReachDisk)
        }
    }

    /// Only what people did has these fields, so all other lines are as they were.
    @Test func whatAPersonDidSaysWho() throws {
        let known = try AuditRecord.Person(name: "Ann", issuer: "https://id.example.com", subject: "a\"\u{202E}")
        let signIn = AuditRecord(time: 0, agent: nil, account: nil, action: .signIn, subject: .account, result: .allowed, person: known)
        #expect(try text(signIn) == #"{"time":"1970-01-01T00:00:00Z","agent":null,"account":null,"action":"signIn","folder":null,"uidValidity":null,"uid":null,"#
            + #""result":"allowed","reason":null,"person":"Ann","issuer":"https://id.example.com","subject":"a\"\u202e"}"# + "\n")
        let stranger = AuditRecord(
            time: 0, agent: nil, account: nil, action: .signIn, subject: .account, result: .refused(.unknownPerson),
            person: try .init(name: nil, issuer: "https://id.example.com", subject: "eve"))
        #expect(try text(stranger).hasSuffix(#""reason":"unknownPerson","person":null,"issuer":"https://id.example.com","subject":"eve"}"# + "\n"))
        let long = String(repeating: "x", count: 513)
        #expect(failure { () throws(AuditLogError) in _ = try AuditRecord.Person(name: long, issuer: "", subject: "") } == .tooLong(limit: 512))
    }

    @Test func aMoveSaysWhereTo() throws {
        let line = try text(try makeRecord(action: .move(to: try .init("a\"\u{202E}")), result: .done))
        #expect(line.hasSuffix(#""action":"move","folder":"INBOX","uidValidity":7,"uid":42,"result":"done","reason":null,"destination":"a\"\u202e"}"# + "\n"))
        let other = try text(try makeRecord(action: .trash))
        #expect(!other.contains("destination"))
    }

    @Test func theStepsOfSendingHaveRecipientsAndTheHash() throws {
        let people = [try address("ann@example.com")]
        let steps: [(AuditRecord.Action, String, Bool)] = [
            (.submit(to: people), "submit", false), (.approve(to: people), "approve", true), (.reject(to: people), "reject", false),
            (.cancel(to: people), "cancel", false), (.expire(to: people), "expire", false), (.send(to: people), "send", true),
        ]
        let digest = SHA256.digest(Array("abc".utf8))
        for (action, name, mustReachDisk) in steps {
            let record = AuditRecord(
                time: 0, agent: try .init("a"), account: try .init("b"), action: action, subject: .account, result: .failed(.expired), digest: digest)
            let line = try text(record)
            #expect(line.contains(#""action":"\#(name)","folder":null"#))
            #expect(line.hasSuffix(#""reason":"expired","recipients":["ann@example.com"],"recipientCount":1,"digest":"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"}"# + "\n"))
            #expect(record.mustReachDisk == mustReachDisk)
        }
    }

    @Test(arguments: [
        ("a\nb\r", #"a\u000ab\u000d"#), ("\u{1B}[2J\u{7F}", #"\u001b[2J\u007f"#), ("a\u{9B}1m", #"a\u009b1m"#),
        ("\"},\\", #"\"},\\"#), ("a\u{2028}b\u{2029}\u{85}", #"a\u2028b\u2029\u0085"#),
        ("\u{202E}gpj.exe\u{2066}\u{200F}", #"\u202egpj.exe\u2066\u200f"#), ("a\u{200B}\u{FEFF}\u{AD}", #"a\u200b\ufeff\u00ad"#),
        ("\u{E0041}", #"\udb40\udc41"#), ("\u{3164}\u{2800}\u{A0}\u{3000}", #"\u3164\u2800\u00a0\u3000"#),
        // A mark may change a letter, but not the quote or an escape.
        ("\u{301}e\u{301}", "\\u0301e\u{301}"), ("\\\u{338}", #"\\\u0338"#), ("a\u{FE0F}", #"a\ufe0f"#),
        ("Büro 日本 😀", "Büro 日本 😀"), ("", ""),
    ])
    func hiddenCharactersAreEscaped(name: String, expected: String) throws {
        let record = try makeRecord(agent: name, folder: name)
        let line = try text(record)
        #expect(line.contains("\"agent\":\"\(expected)\",\"account\""))
        #expect(line.contains("\"folder\":\"\(expected)\",\"uidValidity\""))
        // Nothing is lost.
        let folder = try #require(try fields(record)["folder"] as? String)
        #expect(Array(folder.utf8) == Array(name.utf8))
    }

    @Test func noCharacterAddsALineOrHides() throws {
        for range: ClosedRange<UInt32> in [0...0x33FF, 0xD700...0xFFFF, 0x1F300...0x1F6FF, 0xE0000...0xE01FF] {
            let scalars = range.compactMap(Unicode.Scalar.init)
            for start in stride(from: 0, to: scalars.count, by: 200) {
                let name = String(String.UnicodeScalarView(scalars[start..<min(start + 200, scalars.count)]))
                let line = try text(try makeRecord(folder: name))
                let hidden = line.unicodeScalars.dropLast().filter {
                    $0.value < 0x20 || $0.properties.isDefaultIgnorableCodePoint
                        || [.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory)
                }
                #expect(hidden.isEmpty)
                #expect(line.unicodeScalars.last == "\n")
            }
        }
    }

    @Test func bytesThatAreNotUTF8AreShown() throws {
        let folder = try AuditRecord.FolderName(bytes: [0x61, 0xFF, 0x0A, 0xC3])
        let record = AuditRecord(
            time: 0, agent: try .init("a"), account: try .init("b"), action: .search, subject: .folder(folder), result: .allowed)
        let line = try text(record)
        #expect(line.contains(#""folder":"a\ufffd\u000a\ufffd","uidValidity":null"#))
    }

    @Test func namesHaveALimit() throws {
        let long = String(repeating: "\u{1}", count: 129)
        let agent = failure { () throws(AuditLogError) in _ = try AuditRecord.AgentName(long) }
        let account = failure { () throws(AuditLogError) in _ = try AuditRecord.AccountName(long) }
        let folder = failure { () throws(AuditLogError) in _ = try AuditRecord.FolderName(bytes: Array(repeating: 1, count: 1025)) }
        #expect(agent == .tooLong(limit: 128))
        #expect(account == .tooLong(limit: 128))
        #expect(folder == .tooLong(limit: 1024))
        let longest = try makeRecord(agent: String(long.dropLast()), folder: String(repeating: "\u{1}", count: 1024))
        let count = try longest.line().count
        #expect(count < 8 * 1024)
    }

    @Test func aRefusedSendMayListOnlyTheFirstRecipients() throws {
        let people = Array(repeating: try address("someone@example.com"), count: 5000)
        let refused = try makeRecord(action: .send(to: people), result: .refused(.tooManyRecipients(limit: 10)))
        let count = try refused.line().count
        #expect(count <= AuditRecord.lineLimit)
        let fields = try fields(refused)
        let listed = try #require(fields["recipients"] as? [String])
        #expect(listed.count > 2000 && listed.count < 5000)
        #expect(fields["recipientCount"] as? Int == 5000)

        let allowed = try makeRecord(action: .send(to: people))
        let error = failure { () throws(AuditLogError) in _ = try allowed.line() }
        #expect(error == .tooLong(limit: AuditRecord.lineLimit))
    }
}
