package import HTTPCore
package import MailCore
import MailTransport

/// Changes one message at a time. Only ``Mailbox/change(_:)`` gives one out: a ``Client`` can't become one.
///
/// Every function first checks, on the same connection, what it is about to change: that the folder is open,
/// is the one named and has the expected UIDVALIDITY, and that the message is in it. None of them throws, so
/// that no result gets lost. ``ChangeResult`` says what each one means.
package final class Changer<Transport: ByteStreamTransport, C: Clock> where C.Duration == Duration {
    /// For looking at the message before changing it, in the same piece of work. Reading opens the folder
    /// again with `EXAMINE`, and a change opens it again with `SELECT`.
    package let reader: Client<Transport, C>

    init(_ client: Client<Transport, C>) { reader = client }

    // MARK: Flags

    /// Sets or removes one flag. Other flags stay as they are, also if another program changes them at the
    /// same time.
    package nonisolated(nonsending) func setFlag(_ flag: Flag, _ isSet: Bool, on message: MessageReference) async -> ChangeResult {
        do throws(Stop) {
            let folder = try await find(message)
            // Sending nothing is the surest way to change nothing else.
            if reader.session.evidence.hasFlag(flag) == isSet { return .done(message) }
            if let kept = folder.permanentFlags {
                let isKeyword = !flag.text.hasPrefix(#"\"#)
                guard kept.contains(flag.key) || isKeyword && isSet && kept.contains(#"\*"#) else { return Self.notDone(.flagNotKept) }
            }
            let result = try await change(.setFlag(flag, isSet, message))
            // What the server says about the flags counts more than its yes or no.
            if reader.session.evidence.hasFlag(flag) == isSet { return .done(message) }
            guard result.condition == .ok else { return Self.refused(result) }
            guard try await isStillThere(message, after: result) else { return Self.notDone(.notFound) }
            switch reader.session.evidence.hasFlag(flag) {
            case isSet?: return .done(message)
            case nil: return Self.unproven(result)
            default: return Self.notDone(.noEffect, result)
            }
        } catch { return error.result }
    }

    // MARK: Moves

    /// Moves a message to a folder that exists. Trash and spam folders are refused: see
    /// ``moveToTrash(_:)``.
    ///
    /// Only `MOVE` (RFC 6851) is used. The server must then keep the message in at least one of the two
    /// folders at every moment, so the worst that a broken connection can leave is a second copy.
    package nonisolated(nonsending) func move(_ message: MessageReference, to folder: FolderName) async -> ChangeResult {
        guard folder != message.folder else { return Self.notDone(.sameFolder) }
        do throws(Stop) {
            let folders = try await foldersForMoving(message)
            guard let destination = folders.first(where: { $0.name == folder }) else { return Self.notDone(.folderNotFound) }
            guard destination.use != .trash, destination.use != .junk else { return Self.notDone(.folderIsEmptied) }
            return try await finishMove(message, to: folder)
        } catch { return error.result }
    }

    /// Moves a message to the folder that the server says is for deleted mail (RFC 6154). A name is never
    /// enough.
    package nonisolated(nonsending) func moveToTrash(_ message: MessageReference) async -> ChangeResult {
        do throws(Stop) {
            let trash = try Self.only(.trash, in: try await foldersForMoving(message))
            guard trash != message.folder else { return Self.notDone(.sameFolder) }
            return try await finishMove(message, to: trash)
        } catch { return error.result }
    }

    private nonisolated(nonsending) func foldersForMoving(_ message: MessageReference) async throws(Stop) -> [FolderInfo] {
        // A closed session has forgotten what the server can do.
        guard reader.session.state != .closed else { throw Stop(.interrupted(.closed)) }
        guard reader.session.canMove else { throw Stop(.cannotMove) }
        let folders = try await folders()
        // Some servers open `work` for `Work`. Then the check for the same folder would miss it.
        guard folders.contains(where: { $0.name == message.folder }) else { throw Stop(.folderNotFound) }
        return folders
    }

    private nonisolated(nonsending) func finishMove(_ message: MessageReference, to folder: FolderName) async throws(Stop) -> ChangeResult {
        _ = try await find(message)
        let result = try await change(.move(message, to: folder))
        let evidence = reader.session.evidence
        let isOK = result.condition == .ok
        if let place = evidence.newPlace {
            // It said where the message is, and then that it failed.
            guard isOK else { return Self.unproven(result) }
            return .done(MessageReference(folder: folder, uidValidity: place.uidValidity, uid: place.uid))
        }
        // The message that left may have been this one or another.
        if !isOK, !evidence.hasExpunged { return Self.refused(result) }
        let isThere = try await isStillThere(message, after: result)
        if !isOK { return isThere ? Self.refused(result) : Self.unproven(result) }
        // A server that gives new UIDs didn't, so it moved nothing. If the message is gone all the same,
        // somebody else may have removed it. Other servers never say, so there it must have been the move.
        if reader.session.givesNewUIDs { return isThere ? Self.notDone(.noEffect, result) : Self.unproven(result) }
        return isThere ? Self.unproven(result) : .done(nil)
    }

    // MARK: Drafts

    /// Saves a draft in the folder that the server says is for drafts, marked as a draft and as read. Drafts
    /// that are there already stay: replacing one isn't possible.
    ///
    /// - Parameter nextChunk: gives the message's bytes in order, in chunks of any size, and `nil` after the
    ///   last. It is first called when the server is ready for them. If it throws, or if the bytes aren't
    ///   right, the connection is closed and nothing is saved.
    ///   The time limit is only checked between chunks, so it must not wait for long.
    package nonisolated(nonsending) func saveDraft(
        _ draft: DraftMessage, _ nextChunk: nonisolated(nonsending) () async throws -> ByteBuffer?
    ) async -> ChangeResult {
        guard !draft.needsUTF8 else { return Self.notDone(.notASCII) }
        do throws(Stop) {
            if let limit = reader.session.capabilities?.number("APPENDLIMIT"), UInt64(draft.size) > limit {
                return Self.notDone(.tooLarge(limit: limit))
            }
            let folder = try Self.only(.drafts, in: try await folders())
            let result = try await change(.addDraft(folder, size: draft.size), content: nextChunk)
            guard result.condition == .ok else { return Self.refused(result) }
            return .done(reader.session.evidence.newPlace.map { MessageReference(folder: folder, uidValidity: $0.uidValidity, uid: $0.uid) })
        } catch { return error.result }
    }

    // MARK: Steps

    /// Ends a change with this result.
    private struct Stop: Error {
        let result: ChangeResult

        init(_ result: ChangeResult) { self.result = result }
        init(_ reason: ChangeResult.Reason) { result = .notDone(.init(reason: reason, serverText: nil)) }
    }

    private static func notDone(_ reason: ChangeResult.Reason, _ result: CommandResult? = nil) -> ChangeResult {
        .notDone(.init(reason: reason, serverText: result.map { .init($0.serverText) }))
    }

    private static func refused(_ result: CommandResult) -> ChangeResult {
        notDone(result.isTooBig ? .tooLarge(limit: nil) : .refused(result.reason), result)
    }

    private static func unproven(_ result: CommandResult) -> ChangeResult {
        .uncertain(.init(reason: .noProof, serverText: .init(result.serverText)))
    }

    private nonisolated(nonsending) func folders() async throws(Stop) -> [FolderInfo] {
        do {
            return try await reader.folders()
        } catch let error as SessionError {
            throw Stop(.interrupted(error))
        } catch ReadingError.refused(let reason) {
            throw Stop(.refused(reason))
        } catch CommandRefusal.busy {
            throw Stop(.busy)
        } catch { throw Stop(.refused(nil)) }
    }

    /// The one folder for this use. With two, choosing would be guessing.
    private static func only(_ use: FolderInfo.Use, in folders: [FolderInfo]) throws(Stop) -> FolderName {
        let found = folders.filter { $0.use == use }
        guard found.count == 1 else { throw Stop(.unknownFolder(use)) }
        return found[0].name
    }

    /// Opens the message's folder for changing, unless it is open like that already, and looks for the
    /// message. Returns only if it is there.
    private nonisolated(nonsending) func find(_ message: MessageReference) async throws(Stop) -> Session.Folder {
        if openFolder?.name != message.folder {
            let result = try await prepare(.select(message.folder))
            switch (result.condition, result.reason) {
            case (.ok, _): break
            case (.unusableFolder, _): throw Stop(Self.notDone(.readOnly, result))
            case (_, .notFound?): throw Stop(Self.notDone(.folderNotFound, result))
            default: throw Stop(Self.refused(result))
            }
        }
        guard let folder = openFolder else { throw Stop(.refused(nil)) }
        guard folder.uidValidity == message.uidValidity else { throw Stop(.folderRebuilt) }
        guard !folder.isReadOnly else { throw Stop(.readOnly) }
        let result = try await prepare(.look(message))
        guard result.condition == .ok else { throw Stop(Self.refused(result)) }
        guard reader.session.evidence.isThere else { throw Stop(.notFound) }
        return folder
    }

    /// The folder that is open for changing.
    private var openFolder: Session.Folder? {
        if case .open(let folder) = reader.session.state, folder.isForChanging { folder } else { nil }
    }

    /// Runs a command that changes nothing. If it fails, nothing was done.
    private nonisolated(nonsending) func prepare(_ command: ChangeCommand) async throws(Stop) -> CommandResult {
        switch await reader.perform(command) {
        case .finished(let result): return result
        case .refused(let refusal): throw Self.stop(refusal)
        case .interrupted(let error): throw Stop(.interrupted(error))
        case .badContent(let reason): throw Stop(reason)
        }
    }

    /// Runs the command that makes the change. Returns the server's answer, whatever it is.
    private nonisolated(nonsending) func change(
        _ command: ChangeCommand, content: nonisolated(nonsending) () async throws -> ByteBuffer? = { nil }
    ) async throws(Stop) -> CommandResult {
        switch await reader.perform(command, content: content) {
        case .finished(let result): return result
        case .refused(let refusal): throw Self.stop(refusal)
        case .interrupted(let error):
            guard reader.session.isHandedOver else { throw Stop(.interrupted(error)) }
            throw Stop(.uncertain(.init(reason: .interrupted(error), serverText: nil)))
        case .badContent(let reason): throw Stop(reason)
        }
    }

    /// Looks again after a change that the server answered with `result`. If that fails, the change stays
    /// uncertain.
    private nonisolated(nonsending) func isStillThere(_ message: MessageReference, after result: CommandResult) async throws(Stop) -> Bool {
        switch await reader.perform(.look(message)) {
        case .finished(let look) where look.condition == .ok: return reader.session.evidence.isThere
        case .interrupted(let error):
            throw Stop(.uncertain(.init(reason: .interrupted(error), serverText: .init(result.serverText))))
        default: throw Stop(Self.unproven(result))
        }
    }

    private static func stop(_ refusal: CommandRefusal) -> Stop {
        switch refusal {
        case .busy: Stop(.busy)
        case .folderRebuilt: Stop(.folderRebuilt)
        case .notSupported: Stop(.cannotMove)
        case .wrongState, .notSecure: Stop(.refused(nil))
        }
    }
}

/// A draft to save. Only our own writer's messages can be one, so its header is well formed.
///
/// `MessageWriter` leaves Bcc out of the message, so a saved draft doesn't have those recipients.
package struct DraftMessage: Sendable, Equatable {
    /// The exact size in bytes.
    package let size: Int
    let needsUTF8: Bool

    package init(_ writer: MessageWriter) {
        size = writer.size
        needsUTF8 = writer.needsSMTPUTF8
    }
}

extension Session.Evidence {
    /// `nil` if the server didn't say.
    func hasFlag(_ flag: Flag) -> Bool? { flags.map { $0.contains(flag.key) } }
}
