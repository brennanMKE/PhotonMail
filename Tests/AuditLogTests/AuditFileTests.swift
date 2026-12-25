@testable import AuditLog
import Foundation
import Testing

@Suite(.timeLimit(.minutes(1))) struct AuditFileTests {
    let folder: TestFolder
    let calls = FaultyCalls()

    init() throws { folder = try TestFolder() }

    private func makeFile(sizeLimit: Int = 1000, filesKept: Int = 3) -> AuditFile {
        AuditFile(folder: folder.path, sizeLimit: sizeLimit, filesKept: filesKept, calls: calls)
    }

    private func append(_ text: String, to file: inout AuditFile, forceToDisk: Bool = false) -> AuditLogError? {
        do throws(AuditLogError) {
            try file.append(Array(text.utf8), forceToDisk: forceToDisk)
            return nil
        } catch {
            return error
        }
    }

    // MARK: Who can reach it

    @Test func theFileIsPrivateAndOnlyAddedTo() throws {
        var file = makeFile()
        #expect(append("one\n", to: &file) == nil)
        var again = makeFile()
        #expect(append("two\n", to: &again) == nil)
        let text = try folder.text()
        #expect(text == "one\ntwo\n")
        let mode = try FileManager.default.attributesOfItem(atPath: folder.path())[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test(arguments: [0o720, 0o702, 0o777]) func aFolderOthersCanWriteInIsRefused(mode: Int) throws {
        try folder.setMode(mode, of: folder.path)
        var file = makeFile()
        #expect(append("one\n", to: &file) == .folderNotPrivate)
        try folder.setMode(0o755, of: folder.path)
        #expect(append("one\n", to: &file) == nil)
    }

    @Test func linksAreNotFollowed() throws {
        let other = try TestFolder()
        try other.write("theirs\n", to: "target")
        try FileManager.default.createSymbolicLink(atPath: folder.path(), withDestinationPath: other.path("target"))
        var file = makeFile()
        #expect(append("one\n", to: &file) == .fileNotPrivate)

        try FileManager.default.removeItem(atPath: folder.path())
        try FileManager.default.linkItem(atPath: other.path("target"), toPath: folder.path())
        #expect(append("one\n", to: &file) == .fileNotPrivate)

        try FileManager.default.createSymbolicLink(atPath: other.path("folder"), withDestinationPath: folder.path)
        var linked = AuditFile(folder: other.path("folder"), sizeLimit: 1000, filesKept: 3, calls: calls)
        #expect(append("one\n", to: &linked) == .folderNotPrivate)
        let text = try other.text("target")
        #expect(text == "theirs\n")
    }

    #if canImport(Darwin)
    /// The mode doesn't show these. The same file is used all the time, as in a log that runs.
    @Test(arguments: ["deny:delete", "allow:read", "allow:write", "allow:execute"]) func accessControlLists(entry: String) throws {
        let isFine = entry.hasPrefix("deny")
        var file = makeFile()
        #expect(append("one\n", to: &file) == nil)
        for (path, error) in [(folder.path, AuditLogError.folderNotPrivate), (folder.path(), .fileNotPrivate)] {
            try setAccessList(entry, of: path)
            #expect(append("two\n", to: &file) == (isFine ? nil : error))
            #expect(error.description.contains("chmod -N"))
            try setAccessList(nil, of: path)
            #expect(append("three\n", to: &file) == nil)
        }
        let text = try folder.text()
        #expect(text == (isFine ? "one\ntwo\nthree\ntwo\nthree\n" : "one\nthree\nthree\n"))
    }

    /// `errno` and open files are the only ways to fail here.
    @Test func aListThatCannotBeReadCounts() {
        #expect(AccessList.opens(-1))
    }
    #endif

    @Test func aFileOthersCanReadIsRefused() throws {
        try folder.write("old\n", mode: 0o644)
        var file = makeFile()
        #expect(append("one\n", to: &file) == .fileNotPrivate)
        let text = try folder.text()
        #expect(text == "old\n")
    }

    @Test func aSecondWriterIsRefused() throws {
        try folder.write("")
        var file = makeFile()
        do {
            let other = Descriptor(raw: open(folder.path(), O_RDWR | O_CLOEXEC))
            let locked = flock(other.raw, LOCK_EX | LOCK_NB)
            #expect(locked == 0)
            #expect(append("one\n", to: &file) == .inUse)
            _ = flock(other.raw, LOCK_UN)
        }
        #expect(append("one\n", to: &file) == nil)
    }

    /// A program that is being started has a copy of every open file, until it runs.
    @Test func aCopyDoesNotKeepTheLock() throws {
        try folder.write("")
        func openAgain() -> Descriptor { Descriptor(raw: open(folder.path(), O_RDWR | O_CLOEXEC)) }
        let copy: Int32
        do {
            var file = openAgain()
            let first = file.lock()
            #expect(first == nil)
            copy = dup(file.raw)
            var other = openAgain()
            let second = other.lock()
            #expect(second == EWOULDBLOCK)
        }
        // The other one never had the lock, so its end didn't free it, but the end of the first one did.
        var next = openAgain()
        let third = next.lock()
        #expect(third == nil && copy >= 0)
        close(copy)
    }

    // MARK: Failures

    @Test func aLineCutShortDoesNotDamageTheNext() throws {
        try folder.write("one\ntw")
        var file = makeFile()
        #expect(append("three\n", to: &file) == nil)
        #expect(append("four\n", to: &file) == nil)
        let text = try folder.text()
        #expect(text == "one\ntw\nthree\nfour\n")
    }

    @Test(arguments: 0..<9) func aFullDiskLeavesNoHalfLine(room: Int) throws {
        var file = makeFile()
        #expect(append("one\n", to: &file) == nil)
        calls.set { $0.room = room }
        #expect(append("two\nthree\n", to: &file) == .system(.write, code: ENOSPC))
        let after = try folder.text()
        #expect(after == "one\n")
        calls.set { $0.room = nil }
        #expect(append("four\n", to: &file) == nil)
        let text = try folder.text()
        #expect(text == "one\nfour\n")
    }

    @Test func shortWritesAreContinued() throws {
        calls.set { $0.longestWrite = 3 }
        var file = makeFile()
        #expect(append("0123456789\n", to: &file) == nil)
        let text = try folder.text()
        #expect(text == "0123456789\n")
        #expect(calls.faults.writes == 4)
    }

    @Test func aHalfLineThatCouldNotBeRemovedGoesLater() throws {
        var file = makeFile()
        #expect(append("one\n", to: &file) == nil)
        calls.set { ($0.room, $0.truncateFails) = (5, true) }
        #expect(append("two\nthree\n", to: &file) == .system(.write, code: ENOSPC))
        let half = try folder.text()
        #expect(half == "one\ntwo\nt")
        calls.set { $0.room = nil }
        #expect(append("four\n", to: &file) == .system(.repair, code: EIO))
        // A crash now would leave the half line. The next process ends it.
        var restarted = makeFile()
        #expect(append("five\n", to: &restarted) == nil)
        let text = try folder.text()
        #expect(text == "one\ntwo\nt\nfive\n")
        // Somebody else has added to the file, so nothing is removed any more.
        calls.set { $0.truncateFails = false }
        #expect(append("six\n", to: &file) == nil)
        let last = try folder.text()
        #expect(last == "one\ntwo\nt\nfive\nsix\n")
    }

    @Test func aHalfLineIsRemovedOnceThatWorks() throws {
        var file = makeFile()
        calls.set { ($0.room, $0.truncateFails) = (2, true) }
        #expect(append("one\n", to: &file) == .system(.write, code: ENOSPC))
        calls.set { ($0.room, $0.truncateFails) = (nil, false) }
        #expect(append("two\n", to: &file) == nil)
        let text = try folder.text()
        #expect(text == "two\n")
    }

    @Test func aLineThatDidNotReachTheDiskIsRemoved() throws {
        var file = makeFile()
        calls.set { $0.syncFails = true }
        #expect(append("one\n", to: &file) == nil)
        #expect(append("two\n", to: &file, forceToDisk: true) == .system(.forceToDisk, code: EIO))
        let text = try folder.text()
        #expect(text == "one\n")
        #expect(calls.faults.syncs == 1)
    }

    @Test func aRemovedFolderIsReportedAndNotMadeAgain() throws {
        var file = makeFile()
        #expect(append("one\n", to: &file) == nil)
        try folder.remove()
        #expect(append("two\n", to: &file) == .system(.openFolder, code: ENOENT))
        try folder.create()
        #expect(append("three\n", to: &file) == nil)
        let text = try folder.text()
        #expect(text == "three\n")
    }

    @Test func aMovedFileIsNotWrittenTo() throws {
        var file = makeFile()
        #expect(append("one\n", to: &file) == nil)
        try FileManager.default.moveItem(atPath: folder.path(), toPath: folder.path("moved"))
        #expect(append("two\n", to: &file) == nil)
        let (moved, text) = (try folder.text("moved"), try folder.text())
        #expect(moved == "one\n")
        #expect(text == "two\n")
    }

    @Test func theRealCallsReachTheDisk() throws {
        var file = AuditFile(folder: folder.path, sizeLimit: 8, filesKept: 1, calls: SystemFileCalls())
        #expect(append("one\n", to: &file, forceToDisk: true) == nil)
        #expect(append("two\n", to: &file, forceToDisk: true) == nil)
        let (old, text) = (try folder.text("audit.jsonl.1"), try folder.text())
        #expect(old == "one\n")
        #expect(text == "two\n")
    }

    // MARK: Replacing

    @Test func aFullFileIsReplacedAndTheOldestDeleted() throws {
        var file = makeFile(sizeLimit: 10, filesKept: 2)
        for number in 1...7 { #expect(append("line\(number)\n", to: &file) == nil) }
        let names = try folder.names
        #expect(names == ["audit.jsonl", "audit.jsonl.1", "audit.jsonl.2"])
        let texts = try names.map { try folder.text($0) }
        #expect(texts == ["line7\n", "line6\n", "line5\n"])
        for name in names {
            let mode = try FileManager.default.attributesOfItem(atPath: folder.path(name))[.posixPermissions] as? Int
            #expect(mode == 0o600)
        }
        // Fewer are kept from now on.
        var fewer = makeFile(sizeLimit: 10, filesKept: 1)
        #expect(append("line8\n", to: &fewer) == nil)
        let left = try folder.names
        #expect(left == ["audit.jsonl", "audit.jsonl.1"])
    }

    @Test(arguments: 0..<3) func replacingThatStopsHalfwayLosesNothing(renames: Int) throws {
        for (name, text) in [("audit.jsonl", "line3\n"), ("audit.jsonl.1", "line2\n"), ("audit.jsonl.2", "line1\n")] {
            try folder.write(text, to: name)
        }
        var file = makeFile(sizeLimit: 10)
        calls.set { $0.renamesLeft = renames }
        #expect(append("line4\n", to: &file) == .system(.replace, code: EIO))
        calls.set { $0.renamesLeft = nil }
        #expect(append("line4\n", to: &file) == nil)
        let names = try folder.names
        let texts = try names.map { try folder.text($0) }
        #expect(texts == ["line4\n", "line3\n", "line2\n", "line1\n"])
    }
}
