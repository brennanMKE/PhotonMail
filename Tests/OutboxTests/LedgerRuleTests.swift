import Foundation
import MailCore
@testable import Outbox
import Policy
import Testing

/// The limits, the time rule and the stop switch, one at a time.
@Suite(.timeLimit(.minutes(2))) struct LedgerRuleTests {
    let folder: TestFolder
    let disk: TestDisk
    let clock = TestClock()
    let program: Program

    init() throws {
        folder = try TestFolder()
        disk = TestDisk(folder)
        program = Program(folder, disk, clock)
        try program.file.create()
    }

    /// Asks and, if there is a permit, ends it as sent.
    private func send(
        _ number: Int, count: Int = 1, agent: String = "support", account: String = "work", limits: Limits = Limits(),
        from program: Program? = nil
    ) throws -> SendRefusal? {
        let program = program ?? self.program
        switch program.request(try makeRequest(number, count: count, agent: agent, account: account, limits: limits)) {
        case .success(let id):
            #expect(program.end(id, .sent) == nil)
            return nil
        case .failure(let refusal): return refusal
        }
    }

    // MARK: Limits

    @Test func eachLimitHoldsAndCountsRecipients() throws {
        let hourly = Limits(message: 10, hour: 12, day: 500, account: 500)
        #expect(try send(1, count: 11, limits: hourly) == .overLimit(.message))
        #expect(try send(2, count: 10, limits: hourly) == nil)
        #expect(try send(3, count: 3, limits: hourly) == .overLimit(.agentHour))
        #expect(try send(4, count: 2, limits: hourly) == nil)
        #expect(try send(5, limits: hourly) == .overLimit(.agentHour))
        // Another agent has an hour of its own, but shares the account's day.
        #expect(try send(6, count: 8, agent: "other", limits: Limits(account: 20)) == nil)
        #expect(try send(7, agent: "other", limits: Limits(account: 20)) == .overLimit(.accountDay))
        #expect(try send(8, agent: "other", account: "home", limits: Limits(day: 8)) == .overLimit(.agentDay))
        #expect(try send(9, agent: "other", account: "home", limits: Limits(day: 9)) == nil)
    }

    @Test func theCeilingHoldsForTheWholeService() throws {
        let large = Limits(message: 100, hour: 500, day: 500, account: 500)
        for number in 0..<5 {
            #expect(try send(number, count: 99, agent: "agent\(number)", account: "account\(number)", limits: large) == nil)
        }
        #expect(try send(10, count: 6, agent: "new", account: "new", limits: large) == .overLimit(.serviceDay))
        #expect(try send(11, count: 5, agent: "new", account: "new", limits: large) == nil)
        #expect(try send(12, agent: "newer", account: "newer", limits: large) == .overLimit(.serviceDay))
        #expect(SendLimits.ceiling == 500)
        #expect(AccountLimit(recipientsPerDay: 501) == nil)
        #expect(AccountLimit(recipientsPerDay: 0) == nil)
        #expect(AccountLimit.standard.recipientsPerDay == 100)
    }

    @Test func aMessageTo100000PeopleIsRefused() throws {
        let one = try addresses(0..<1)
        let recipients = Array(repeating: one[0], count: 100_000)
        let largest = Limits(message: 500, hour: 500, day: 500, account: 500)
        #expect(program.request(try makeRequest(1, recipients: recipients, limits: largest)) == .failure(.overLimit(.message)))
        let counted = try program.counted()
        #expect(counted == 0)
    }

    @Test func aLoopOf100000MessagesStopsEverything() throws {
        let recipients = try addresses(0..<1)
        var (granted, overLimit, stopped) = (0, 0, 0)
        for number in 0..<100_000 {
            switch program.request(try makeRequest(number, recipients: recipients)) {
            case .success(let id):
                granted += 1
                #expect(program.end(id, .sent) == nil)
            case .failure(.overLimit(.agentHour)): overLimit += 1
            case .failure(.stopped): stopped += 1
            case .failure(let refusal): Issue.record("\(refusal)")
            }
        }
        #expect(granted == 20)
        #expect(overLimit == 10)
        #expect(stopped == 99_970)
        // Refusals after that write nothing.
        #expect(disk.syncCount < 60)
        let status = try program.file.status()
        #expect(status.stop == .limits)
    }

    @Test func recipientsMustBeGivenOnce() throws {
        let two = try addresses(0..<2)
        #expect(program.request(try makeRequest(1, recipients: [])) == .failure(.noRecipients))
        #expect(program.request(try makeRequest(1, recipients: two + [two[0]])) == .failure(.duplicateRecipient(index: 2)))
        #expect(program.request(try makeRequest(1, recipients: two)) == .success(1))
    }

    @Test func aMessageThatWasNotSentCountsButMayBeTriedAgain() throws {
        for _ in 0..<2 {
            let id = try program.request(try makeRequest(1, count: 10)).get()
            #expect(program.request(try makeRequest(1, count: 10)) == .failure(.alreadyTried(nil)))
            #expect(program.end(id, .notSent) == nil)
        }
        #expect(program.request(try makeRequest(1, count: 10)) == .failure(.overLimit(.agentHour)))
        let counted = try program.counted()
        #expect(counted == 20)
    }

    @Test func aPermitEndsOnce() throws {
        let id = try program.request(try makeRequest(1, count: 1)).get()
        #expect(program.end(id, .unknown) == nil)
        #expect(program.end(id, .notSent) == nil)
        #expect(program.request(try makeRequest(1, count: 1)) == .failure(.alreadyTried(.unknown)))
    }

    // MARK: Time

    @Test func windowsSlide() throws {
        #expect(try send(1, count: 10) == nil)
        clock.advance(hour / 2)
        #expect(try send(2, count: 10) == nil)
        clock.advance(hour / 2)
        #expect(try send(3) == .overLimit(.agentHour))
        clock.advance(1)
        #expect(try send(4, count: 10) == nil)
        #expect(try send(5) == .overLimit(.agentHour))
        clock.advance(hour + 1)
        #expect(try send(6, count: 10) == nil)
        clock.advance(hour + 1)
        #expect(try send(7, count: 10) == nil)
        clock.advance(hour + 1)
        #expect(try send(8) == .overLimit(.agentDay))
        // Only the first message is more than a day old.
        clock.advance(day - 4 * hour - 2)
        #expect(try send(9, count: 10) == nil)
        #expect(try send(10) == .overLimit(.agentDay))
    }

    /// Otherwise permits could be collected for a day and used together with those of the next day.
    @Test func anOpenPermitCountsHoweverLongItIsOpen() throws {
        let first = try program.request(try makeRequest(1, count: 10)).get()
        let second = try program.request(try makeRequest(2, count: 10)).get()
        clock.advance(3 * day)
        #expect(try send(3) == .overLimit(.agentHour))
        #expect(program.end(first, .sent) == nil)
        #expect(program.end(second, .sent) == nil)
        // It may have gone out just now, so the windows start now.
        clock.advance(hour)
        #expect(try send(4) == .overLimit(.agentHour))
        clock.advance(1)
        #expect(try send(5) == nil)
    }

    @Test(arguments: [-400, -1, 1, 400] as [Int64]) func theWallClockDecidesNothing(days: Int64) throws {
        #expect(try send(1, count: 10) == nil)
        #expect(try send(2, count: 10) == nil)
        for (number, error) in [days, 0, -days].enumerated() {
            clock.setWall(error: error * 86400)
            #expect(try send(10 + number) == .overLimit(.agentHour))
            program.file.close()
            #expect(try send(20 + number) == .overLimit(.agentHour))
        }
        clock.setWall(error: days * 86400)
        clock.advance(hour + 1)
        #expect(try send(30) == nil)
    }

    @Test func timeBetweenTwoRunsCounts() throws {
        #expect(try send(1, count: 10) == nil)
        #expect(try send(2, count: 10) == nil)
        program.file.close()
        clock.advance(hour + 1)
        #expect(try send(3, from: Program(folder, disk, clock)) == nil)
    }

    /// Nobody can say how long the machine was off, so limits last longer then, but not forever.
    @Test func timeWhileTheMachineWasOffDoesNotCount() throws {
        #expect(try send(1, count: 10) == nil)
        #expect(try send(2, count: 10) == nil)
        clock.advance(hour / 2)
        // Ending in good order keeps the time until then.
        program.file.close()
        clock.advance(10 * day)
        clock.reboot(origin: 5 * day)
        let next = Program(folder, disk, clock)
        #expect(try send(3, from: next) == .overLimit(.agentHour))
        clock.advance(hour / 2)
        #expect(try send(4, from: next) == .overLimit(.agentHour))
        clock.advance(1)
        #expect(try send(5, from: next) == nil)
    }

    @Test func aClockThatGoesBackwardsChangesNothing() throws {
        #expect(try send(1, count: 10) == nil)
        #expect(try send(2, count: 10) == nil)
        clock.advance(-2 * hour)
        #expect(try send(3) == .overLimit(.agentHour))
        program.file.close()
        #expect(try send(4) == .overLimit(.agentHour))
        clock.advance(3 * hour + 2)
        #expect(try send(5) == nil)
    }

    @Test func theSystemClockMovesForwardAndNamesTheBoot() {
        let first = LedgerClock.system.read(), second = LedgerClock.system.read()
        #expect(first.boot == second.boot)
        #expect(first.boot.count >= 32)
        #expect(second.elapsed >= first.elapsed)
        #expect(first.elapsed > 0)
        #expect(abs(first.wall - Int64(Date().timeIntervalSince1970)) < 60)
    }

    // MARK: The stop switch

    @Test func theSwitchSurvivesARestartAndOnlyResumingTurnsItOff() throws {
        let open = try program.request(try makeRequest(1, count: 10)).get()
        #expect(program.stop() == nil)
        #expect(!program.allowsSending)
        #expect(try send(2) == .stopped)
        // The result of a send that was under way is still written down.
        #expect(program.end(open, .notSent) == nil)
        clock.advance(30 * day)
        let next = Program(folder, disk, clock)
        program.file.close()
        #expect(try send(3, from: next) == .stopped)
        #expect(try next.file.status().stop == .owner)
        #expect(next.resume() == nil)
        #expect(next.allowsSending)
        #expect(try send(4, from: next) == nil)
    }

    @Test func resumingGivesNoRecipientsBack() throws {
        #expect(try send(1, count: 10) == nil)
        #expect(try send(2, count: 10) == nil)
        #expect(program.stop() == nil)
        #expect(program.resume() == nil)
        #expect(try send(3) == .overLimit(.agentHour))
    }

    @Test func tenHitsInAnHourTurnTheSwitchOn() throws {
        for number in 0..<9 { #expect(try send(number, count: 11, agent: "agent\(number % 3)") == .overLimit(.message)) }
        // They are remembered across a restart, and forgotten after an hour.
        program.file.close()
        #expect(try send(20) == nil)
        clock.advance(hour + 1)
        for number in 30..<39 { #expect(try send(number, count: 11) == .overLimit(.message)) }
        #expect(program.allowsSending)
        #expect(try send(40, count: 11) == .overLimit(.message))
        #expect(!program.allowsSending)
        #expect(try send(41, agent: "innocent") == .stopped)
        #expect(program.resume() == nil)
        #expect(try send(42, count: 11) == .overLimit(.message))
        #expect(try send(43) == nil)
    }

    /// Also if only the last step failed, so that the record is in the file.
    @Test(arguments: [1, 2]) func resumingThatFailsLeavesTheSwitchOn(call: Int) throws {
        #expect(program.stop() == nil)
        disk.plan(.failAfter, inCalls: call)
        #expect(program.resume() != nil)
        #expect(!program.allowsSending)
        #expect(try send(1) == .stopped)
        #expect(try send(2, from: { program.file.close(); return Program(folder, disk, clock) }()) == .stopped)
        #expect(program.resume() == nil)
        #expect(try send(3) == nil)
    }

    @Test func stoppingHoldsEvenIfTheDiskIsFull() throws {
        let open = try program.request(try makeRequest(1, count: 1)).get()
        disk.set { $0.room = 0 }
        #expect(program.stop() == .system(.write, code: ENOSPC))
        #expect(!program.allowsSending)
        #expect(program.end(open, .notSent) != nil)
        disk.set { $0.room = nil }
        #expect(try send(2) == .stopped)
        #expect(try send(3, from: { program.file.close(); return Program(folder, disk, clock) }()) == .stopped)
    }

    @Test func aHitThatCannotBeWrittenStillStops() throws {
        for number in 0..<9 { #expect(try send(number, count: 11) == .overLimit(.message)) }
        disk.plan(.fail, inCalls: 1)
        #expect(try send(10, count: 11) == .ledger(.system(.write, code: EIO)))
        #expect(!program.allowsSending)
        #expect(try send(11) == .stopped)
    }
}
