import MailTestSupport
@testable import AuditLog
import Foundation
import Synchronization
import Testing

@Suite(.timeLimit(.minutes(1))) struct AuditLogTests {
    let folder: TestFolder
    let calls = FaultyCalls()

    init() throws { folder = try TestFolder() }

    private func makeLog(_ change: (inout AuditLog.Settings) -> Void = { _ in }) -> AuditLog {
        var settings = AuditLog.Settings()
        change(&settings)
        return AuditLog(folder: folder.path, settings: settings, calls: calls)
    }

    private func attempt(_ log: AuditLog, _ record: AuditRecord) async -> AuditLogError? {
        do throws(AuditLogError) {
            try await log.record(record)
            return nil
        } catch {
            return error
        }
    }

    private func waitForRecords(_ count: Int, in log: AuditLog) async throws {
        do { while log.waitingCount < count { try await pause() } } catch {
            // The records that wait would wait forever, and the test with them.
            await stop(log)
            throw error
        }
    }

    /// Runs the log only for what waits already.
    private func stop(_ log: AuditLog) async {
        await withTaskGroup(of: Void.self) { runner in
            runner.cancelAll()
            runner.addTask { await log.run() }
        }
    }

    /// The UIDs in the files, oldest first.
    private func uids() throws -> [Int] {
        let names = try folder.names.sorted { Int($0.split(separator: ".").last!) ?? 0 > Int($1.split(separator: ".").last!) ?? 0 }
        return try names.flatMap { name in
            try folder.text(name).split(separator: "\n").map { line in
                let object = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
                return try #require(object?["uid"] as? Int)
            }
        }
    }

    @Test func aRecordIsWrittenWhenTheCallReturns() async throws {
        let log = makeLog()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { await log.run() }
            for uid in 1...3 {
                try await log.record(try makeRecord(uid: UInt32(uid)))
                let written = try uids()
                #expect(written == Array(1...uid))
            }
            #expect(calls.faults.syncs == 0)
            try await log.record(try makeRecord(action: .send(to: [try address("ann@example.com")])))
            #expect(calls.faults.syncs == 1)
            group.cancelAll()
        }
    }

    /// Once until it changes.
    @Test func theOwnerIsToldWhyNothingIsWritten() async throws {
        let reports = Mutex<[AuditLogError?]>([])
        let log = AuditLog(folder: folder.path, settings: AuditLog.Settings(), calls: calls) { problem in reports.withLock { $0.append(problem) } }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await log.run() }
            for mode in [0o700, 0o777, 0o777, 0o700, 0o700] {
                try? folder.setMode(mode, of: folder.path)
                #expect(await attempt(log, try! makeRecord()) == (mode == 0o700 ? nil : .folderNotPrivate))
            }
            group.cancelAll()
        }
        #expect(reports.withLock { $0 } == [.folderNotPrivate, nil])
    }

    @Test func waitingRecordsShareOneWriteAndOneSync() async throws {
        let log = makeLog()
        let records = try (0..<20).map { uid in
            try makeRecord(uid: UInt32(uid), action: uid % 2 == 0 ? .read : .send(to: [try address("ann@example.com")]))
        }
        try await withThrowingTaskGroup(of: AuditLogError?.self) { group in
            for record in records { group.addTask { await attempt(log, record) } }
            try await waitForRecords(20, in: log)
            try await withThrowingTaskGroup(of: Void.self) { runner in
                runner.addTask { await log.run() }
                for try await error in group { #expect(error == nil) }
                runner.cancelAll()
            }
        }
        let written = try uids()
        #expect(written.sorted() == Array(0..<20))
        #expect(calls.faults.writes == 1)
        #expect(calls.faults.syncs == 1)
    }

    @Test func aFullDiskIsReportedForEachRecordAndCanBeRecoveredFrom() async throws {
        let log = makeLog()
        let records = try (0..<10).map { try makeRecord(uid: UInt32($0)) }
        calls.set { $0.room = 500 }
        try await withThrowingTaskGroup(of: AuditLogError?.self) { group in
            for record in records { group.addTask { await attempt(log, record) } }
            try await waitForRecords(10, in: log)
            try await withThrowingTaskGroup(of: Void.self) { runner in
                runner.addTask { await log.run() }
                for try await error in group { #expect(error == .system(.write, code: ENOSPC)) }
                calls.set { $0.room = nil }
                let error = await attempt(log, records[3])
                #expect(error == nil)
                runner.cancelAll()
            }
        }
        let written = try uids()
        #expect(written == [3])
    }

    @Test func stoppingWritesWhatIsWaitingAndAcceptsNoMore() async throws {
        let log = makeLog()
        let record = try makeRecord(uid: 1)
        try await withThrowingTaskGroup(of: AuditLogError?.self) { group in
            for _ in 0..<5 { group.addTask { await attempt(log, record) } }
            try await waitForRecords(5, in: log)
            await stop(log)
            for try await error in group { #expect(error == nil) }
        }
        let late = await attempt(log, record)
        #expect(late == .notAccepted)
        let written = try uids()
        #expect(written == [1, 1, 1, 1, 1])
    }

    @Test func tooManyWaitingRecordsAreRefused() async throws {
        let log = makeLog { $0.waitingLimit = 2 }
        let record = try makeRecord()
        try await withThrowingTaskGroup(of: AuditLogError?.self) { group in
            for _ in 0..<2 { group.addTask { await attempt(log, record) } }
            try await waitForRecords(2, in: log)
            let error = await attempt(log, record)
            #expect(error == .notAccepted)
            await stop(log)
            for try await error in group { #expect(error == nil) }
        }
    }

    @Test func manyWritersLoseNothingWhileFilesAreReplaced() async throws {
        let log = makeLog { ($0.fileSizeLimit, $0.filesKept) = (2000, 100) }
        calls.set { $0.longestWrite = 700 }
        await withTaskGroup(of: Void.self) { runner in
            runner.addTask { await log.run() }
            await withTaskGroup(of: Void.self) { writers in
                for writer in 0..<10 {
                    writers.addTask {
                        for number in 0..<20 {
                            guard let record = try? makeRecord(uid: UInt32(writer * 100 + number)) else { return }
                            let error = await attempt(log, record)
                            #expect(error == nil)
                        }
                    }
                }
            }
            runner.cancelAll()
        }
        let written = try uids()
        #expect(written.count == 200)
        for writer in 0..<10 {
            // One writer's records keep their order.
            #expect(written.filter { $0 / 100 == writer } == (0..<20).map { writer * 100 + $0 })
        }
        for name in try folder.names {
            let size = try folder.text(name).utf8.count
            #expect(size <= 2000)
        }
    }
}
