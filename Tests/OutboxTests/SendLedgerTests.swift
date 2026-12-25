import MailTestSupport
import Foundation
@testable import Outbox
import Testing

/// The calls that the rest of PhotonMail uses.
@Suite(.timeLimit(.minutes(1))) struct SendLedgerTests {
    let folder: TestFolder
    let disk: TestDisk
    let clock = TestClock()

    init() throws {
        folder = try TestFolder()
        disk = TestDisk(folder)
        let program = Program(folder, disk, clock)
        try program.file.create()
    }

    private func makeLedger() -> SendLedger { SendLedger(folder: folder.path, calls: disk, clock: clock.clock) }

    /// Runs `body` beside a ledger, and ends the ledger in good order.
    private func withLedger(_ body: (SendLedger) async throws -> Void) async throws {
        let ledger = makeLedger()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { await ledger.run() }
            try await body(ledger)
            group.cancelAll()
        }
    }

    /// Asks, sends if it may, and says so.
    private func send(_ ledger: SendLedger, _ request: PermitRequest, _ outcome: SendOutcome = .sent) async -> SendRefusal? {
        do throws(SendRefusal) {
            let permit = try await ledger.permit(for: request)
            let maySend = permit.maySend
            do throws(LedgerError) { try await permit.finish(maySend ? outcome : .notSent) } catch { return .ledger(error) }
            return maySend ? nil : .stopped
        } catch {
            return error
        }
    }

    /// `#expect` can't take a value that can't be copied.
    private func expect(_ permit: borrowing SendPermit, maySend: Bool, sourceLocation: SourceLocation = #_sourceLocation) {
        let answer = permit.maySend
        #expect(answer == maySend, sourceLocation: sourceLocation)
    }

    private func finish(_ permit: consuming SendPermit, _ outcome: SendOutcome) async -> LedgerError? {
        do throws(LedgerError) {
            try await permit.finish(outcome)
            return nil
        } catch {
            return error
        }
    }

    private func attempt(_ body: () async throws(LedgerError) -> Void) async -> LedgerError? {
        do throws(LedgerError) {
            try await body()
            return nil
        } catch {
            return error
        }
    }

    @Test func aPermitIsForOneMessage() async throws {
        try await withLedger { ledger in
            let request = try makeRequest(1, count: 3)
            let permit = try await ledger.permit(for: request)
            expect(permit, maySend: true)
            let (permitted, recipients) = (permit.request.digest, permit.request.recipients)
            #expect(permitted == digest(1))
            #expect(recipients == request.recipients)
            try await permit.finish(.sent)
            let again = await send(ledger, request)
            #expect(again == .repeated(.sent, submitted: request.operation.submitted))
            // The same bytes from another command.
            let same = await send(ledger, try makeRequest(1, count: 3))
            #expect(same == .alreadyTried(.sent))
            let status = try await ledger.status()
            #expect(status == LedgerStatus(stop: nil, countedToday: 3, unknown: []))
        }
    }

    @Test func askingCountsOnlyHits() async throws {
        try await withLedger { ledger in
            let good = try makeRequest(1, count: 3), tooMany = try makeRequest(2, count: 11)
            for _ in 0..<20 {
                let refusal = await ledger.refusal(of: good)
                #expect(refusal == nil)
            }
            var status = try await ledger.status()
            #expect(status.countedToday == 0)
            for number in 1...11 {
                let refusal = await ledger.refusal(of: tooMany)
                #expect(refusal == (number <= 10 ? .overLimit(.message) : .stopped))
            }
            let refusal = await ledger.refusal(of: good)
            #expect(refusal == .stopped)
            status = try await ledger.status()
            #expect(status.stop == .limits)
        }
        let ended = makeLedger()
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await ended.run() }
            group.cancelAll()
        }
        let refusal = await ended.refusal(of: try makeRequest(1, count: 3))
        #expect(refusal == .ledger(.notAccepted))
    }

    @Test func aDroppedPermitIsUnknown() async throws {
        try await withLedger { ledger in
            do { _ = try await ledger.permit(for: try makeRequest(1, count: 3)) }
            let again = await send(ledger, try makeRequest(1, count: 3))
            #expect(again == .alreadyTried(.unknown))
            let status = try await ledger.status()
            #expect(status.unknown.map(\.recipientCount) == [3])
            #expect(status.countedToday == 3)
        }
    }

    @Test func manyTasksAtOnceStayWithinTheLimit() async throws {
        try await withLedger { ledger in
            let requests = try (0..<60).map { try makeRequest($0, count: 3, agent: "agent\($0 % 6)") }
            let results = await withTaskGroup(of: SendRefusal?.self) { group in
                for request in requests { group.addTask { await send(ledger, request) } }
                return await group.reduce(into: []) { $0.append($1) }
            }
            // 6 agents with 20 an hour each could send 108, and the account allows 100. Hits stop it earlier.
            let sent = results.count { $0 == nil }
            #expect(sent * 3 <= 100)
            #expect(sent > 0)
            let status = try await ledger.status()
            #expect(status.countedToday <= 100)
            #expect(status.countedToday >= sent * 3)
        }
    }

    @Test func stoppingReachesPermitsAtOnce() async throws {
        let ledger = makeLedger()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { await ledger.run() }
            let permit = try await ledger.permit(for: try makeRequest(1, count: 1))
            expect(permit, maySend: true)
            try await ledger.stop()
            expect(permit, maySend: false)
            let refusal = await send(ledger, try makeRequest(2, count: 1))
            #expect(refusal == .stopped)
            try await ledger.resume()
            expect(permit, maySend: true)
            try await permit.finish(.sent)
            group.cancelAll()
        }
    }

    /// The queue is full and the disk doesn't work, but the call to stop still counts.
    @Test func stoppingHoldsWithoutTheTask() async throws {
        let ledger = makeLedger()
        let requests = try (0..<SendLedger.waitingLimit).map { try makeRequest($0, count: 1) }
        try await withThrowingTaskGroup(of: SendRefusal?.self) { group in
            for request in requests { group.addTask { await send(ledger, request) } }
            do { while ledger.waitingCount < SendLedger.waitingLimit { try await pause() } } catch {
                // The requests that wait would wait forever, and the test with them.
                await withTaskGroup(of: Void.self) { runner in
                    runner.cancelAll()
                    runner.addTask { await ledger.run() }
                }
                throw error
            }
            let error = await attempt { () async throws(LedgerError) in try await ledger.stop() }
            #expect(error == .notAccepted)
            try await withThrowingTaskGroup(of: Void.self) { runner in
                runner.addTask { await ledger.run() }
                for try await refusal in group { #expect(refusal == .stopped) }
                runner.cancelAll()
            }
        }
        let next = Program(folder, disk, clock)
        let status = try next.file.status()
        #expect(status.stop == .owner)
        #expect(status.countedToday == 0)
    }

    @Test func aFailedDiskIsSeenByOpenPermits() async throws {
        try await withLedger { ledger in
            let permit = try await ledger.permit(for: try makeRequest(1, count: 1))
            disk.set { $0.room = 0 }
            let refusal = await send(ledger, try makeRequest(2, count: 1))
            #expect(refusal == .ledger(.system(.write, code: ENOSPC)))
            expect(permit, maySend: false)
            let error = await finish(permit, .notSent)
            #expect(error == .system(.write, code: ENOSPC))
            disk.set { $0.room = nil }
            let again = await send(ledger, try makeRequest(1, count: 1))
            #expect(again == nil)
        }
    }

    @Test func endingTheTaskEndsAllCalls() async throws {
        let ledger = makeLedger()
        let request = try makeRequest(1, count: 2)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { await ledger.run() }
            let permit = try await ledger.permit(for: request)
            group.cancelAll()
            try await group.waitForAll()
            expect(permit, maySend: false)
            let error = await finish(permit, .sent)
            #expect(error == .notAccepted)
        }
        let refusal = await send(ledger, try makeRequest(2, count: 1))
        #expect(refusal == .ledger(.notAccepted))
        // The folder is free again, and the message whose result came too late is unknown.
        let next = Program(folder, disk, clock)
        let status = try next.file.status()
        #expect(status.unknown.map(\.recipientCount) == [2])
    }

    @Test func aSecondLedgerOnTheFolderSendsNothing() async throws {
        try await withLedger { first in
            try await withLedger { second in
                let request = try makeRequest(1, count: 1)
                let one = await send(first, request)
                // Whichever opened it first has it.
                let two = await send(second, try makeRequest(2, count: 1))
                #expect([one, two].contains(.ledger(.inUse)))
                #expect([one, two].contains(nil))
            }
        }
    }

    @Test func theRealClockAndDiskWork() async throws {
        let real = try TestFolder()
        try await SendLedger.create(folder: real.path)
        let error = await attempt { () async throws(LedgerError) in try await SendLedger.create(folder: real.path) }
        #expect(error == .alreadyExists)
        for number in 1...2 {
            let ledger = SendLedger(folder: real.path)
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { await ledger.run() }
                let refusal = await send(ledger, try makeRequest(number, count: 10))
                #expect(refusal == nil)
                let status = try await ledger.status()
                #expect(status.countedToday == number * 10)
                group.cancelAll()
            }
        }
    }
}
