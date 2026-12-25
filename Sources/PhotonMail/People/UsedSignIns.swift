import AgentInterface
import AuditLog
import HTTPCore

/// The fresh sign-ins that were used: the file `approvals` in the `dataFolder`. Each approves one thing once, also after a restart.
///
/// It is written, and forced to the disk, **before** anything is approved. If that fails, or the file can't be read, nothing is
/// approved. After a crash in between, the sign-in counts as used, and the person has to sign in again.
struct UsedSignIns: Sendable {
    static let name = "approvals"
    /// One that is older than this can't come back, because PhotonHTTP lets nobody take longer than 10 minutes for a sign-in.
    static let lifetime: Int64 = 24 * 3600
    static let limit = 1000

    enum Problem: Error, Equatable {
        /// This sign-in was used, or not a newer one than the last of this person.
        case used
        /// 1000 in a day. No person does that.
        case tooMany
        case file(PrivateFile.Problem)
    }

    /// For the owner.
    static func words(for problem: PrivateFile.Problem) -> String {
        if case .damaged = problem {
            return "it is damaged. Stop PhotonMail, remove the file and start it again. It only has which sign-ins were used, not longer than for a day"
        }
        return problem.description
    }

    private struct Entry {
        let id: String
        let person: PersonID
        let signedInAt: Int64
        let usedAt: Int64
    }

    private let file: PrivateFile

    init(dataFolder: String, calls: any PasswordFileCalls = SystemFileCalls()) {
        file = PrivateFile(Self.name, in: dataFolder, calls: calls, isForRoot: false)
    }

    /// Returns only if the sign-in is on the disk as used, and wasn't there before.
    ///
    /// One sign-in at the provider is good for one thing. So it must be later than every one that this person used before: some
    /// providers might answer a second question with the first sign-in.
    func use(_ id: String, of person: PersonID, signedInAt: Int64, at time: Int64) async throws(Problem) {
        let result: Result<Problem?, PrivateFile.Problem> = await blocking { [file] in
            var problem: Problem?
            do throws(PrivateFile.Problem) {
                _ = try file.change(patience: 40) { bytes throws(PrivateFile.Problem) in
                    var entries = try bytes.map(Self.entries) ?? []
                    guard !entries.contains(where: { $0.id == id || ($0.person == person && $0.signedInAt >= signedInAt) }) else {
                        problem = .used
                        return nil
                    }
                    entries.removeAll { $0.usedAt < time - Self.lifetime && $0.signedInAt < time - Self.lifetime }
                    guard entries.count < Self.limit else {
                        problem = .tooMany
                        return nil
                    }
                    entries.append(Entry(id: id, person: person, signedInAt: signedInAt, usedAt: time))
                    return Self.text(entries)
                }
                return .success(problem)
            } catch { return .failure(error) }
        }
        switch result {
        case .success(nil): return
        case .success(let problem?): throw problem
        case .failure(let problem): throw .file(problem)
        }
    }

    // MARK: The text

    /// One JSON object in one line.
    private static func text(_ entries: [Entry]) -> [UInt8] {
        let used = entries.map { entry in
            [
                "id": .string(entry.id), "issuer": .string(entry.person.issuer), "subject": .string(entry.person.subject),
                "signedInAt": .integer(entry.signedInAt), "usedAt": .integer(entry.usedAt),
            ] as JSONOutput
        }
        return PrivateFile.line(["version": .integer(1), "used": .array(used)])
    }

    /// Anything unexpected makes all of it damaged.
    private static func entries(_ bytes: [UInt8]) throws(PrivateFile.Problem) -> [Entry] {
        guard case .array(let values) = PrivateFile.file(bytes, ["used"])?["used"]?.content else { throw .damaged }
        var entries: [Entry] = []
        for value in values {
            guard let members = PrivateFile.members(of: value, ["id", "issuer", "subject", "signedInAt", "usedAt"]),
                  case .string(let id) = members["id"]?.content, case .string(let issuer) = members["issuer"]?.content,
                  case .string(let subject) = members["subject"]?.content, case .integer(let signedInAt) = members["signedInAt"]?.content,
                  case .integer(let usedAt) = members["usedAt"]?.content
            else { throw .damaged }
            entries.append(Entry(
                id: String(decoding: id, as: UTF8.self),
                person: PersonID(issuer: String(decoding: issuer, as: UTF8.self), subject: String(decoding: subject, as: UTF8.self)),
                signedInAt: Int64(signedInAt), usedAt: Int64(usedAt)))
        }
        return entries
    }
}
