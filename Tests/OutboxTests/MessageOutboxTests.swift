import AuditLog
import Foundation
import HTTPCore
import MailCore
@testable import Outbox
import Policy
import Testing

@Suite(.timeLimit(.minutes(2))) struct MessageOutboxTests {
    let world: OutboxWorld
    private let minute: Int64 = 60_000

    init() throws { world = try OutboxWorld() }

    private func exempt(_ people: [String] = ["bob@example.com"], limits: Limits = Limits()) throws -> SendAuthority {
        try makeAuthority(try makeRole(.never, to: people, limits: limits))
    }

    // MARK: Approval

    @Test func anApprovedMessageGoesOutOnce() async throws {
        try await world.run { outbox, ledger in
            let submission = makeSubmission(to: ["bob@example.com"], cc: ["cat@example.com"], bcc: ["dan@example.com"])
            let (id, status) = try await outbox.submit(submission)
            #expect(status == .waitingForApproval)
            let item = try #require(outbox.items().first)
            #expect(item.id == id && item.status == .waitingForApproval && outbox.items().count == 1)

            let sender = world.sender()
            let early = await outbox.refusalOfSending(id, sender)
            #expect(early == .notApproved)
            #expect(sender.callCount == 0)

            try await outbox.approve(OwnerProof(id: id, digest: item.digest))
            #expect(outbox.items().first?.status == .ready)
            let report = try await outbox.send(id, through: sender)
            #expect(report == .init(delivery: .sent, heldBack: nil, isRecorded: true))

            let sent = try #require(world.wire.sent.first)
            #expect(sent.recipients == ["bob@example.com", "cat@example.com", "dan@example.com"])
            #expect(sent.text.contains("Subject: Message 1\r\n") && sent.text.hasSuffix("\r\n\r\nHello\r\n"))
            #expect(!sent.text.contains("dan@"))

            #expect(outbox.items().isEmpty)
            let again = await outbox.refusalOfSending(id, sender)
            #expect(again == .notFound)
            #expect(world.wire.sent.count == 1)
            let counted = try await ledger.status().countedToday
            #expect(counted == 3)

            #expect(world.recorder.steps == ["submit allowed", "approve allowed", "send allowed", "send done"])
            #expect(world.recorder.records.allSatisfy { $0.digest == item.digest.words && $0.action.people.count == 3 })
        }
    }

    @Test func anApprovalIsForOneMessageOnly() async throws {
        try await world.run { outbox, _ in
            let first = try await outbox.submit(makeSubmission(1)).id
            let approved = try #require(outbox.items().first).digest
            // Each differs from the first in one thing.
            for changed in [
                makeSubmission(1, text: "Hello!"), makeSubmission(1, to: ["eve@example.com"]),
                makeSubmission(1, bcc: ["eve@example.com"]), makeSubmission(2),
            ] {
                let id = try await outbox.submit(changed).id
                let error = await outbox.refusalOfApproving(id, approved)
                #expect(error == .otherMessage)
                let sending = await outbox.refusalOfSending(id, world.sender())
                #expect(sending == .notApproved)
            }
            try await outbox.approve(OwnerProof(id: first, digest: approved))
            _ = try await outbox.send(first, through: world.sender())
            #expect(world.wire.sent.map(\.recipients) == [["bob@example.com"]])
            // The first one's approval did nothing for the others.
            #expect(outbox.items().count == 4 && outbox.items().allSatisfy { $0.status == .waitingForApproval })
        }
    }

    @Test func anApprovalWorksOnce() async throws {
        try await world.run { outbox, _ in
            let id = try await outbox.submit(makeSubmission()).id
            let digest = try #require(outbox.items().first).digest
            try await outbox.approve(OwnerProof(id: id, digest: digest))
            let twice = await outbox.refusalOfApproving(id, digest)
            #expect(twice == .alreadyUsed)

            // A second call while the first is sending.
            let sender = world.sender()
            sender.beforeDot = { [world] in
                let other = await outbox.refusalOfSending(id, world.sender())
                #expect(other == .alreadyUsed)
                let approval = await outbox.refusalOfApproving(id, digest)
                #expect(approval == .alreadyUsed)
            }
            _ = try await outbox.send(id, through: sender)
            let late = await outbox.refusalOfApproving(id, digest)
            #expect(late == .notFound)
            // The same bytes again have a new ID, so the old approval has no meaning, and the ledger knows them.
            let same = await outbox.refusalOfSubmitting(makeSubmission())
            #expect(same == .ledger(.alreadyTried(.sent)))
            #expect(world.wire.sent.count == 1)
        }
    }

    @Test func manyCallsAtOnceSendOnce() async throws {
        for number in 1...20 {
            try await world.run { outbox, _ in
                let id = try await outbox.submitAndApprove(makeSubmission(number))
                await withTaskGroup(of: Void.self) { group in
                    for _ in 0..<8 { group.addTask { [world] in _ = await outbox.refusalOfSending(id, world.sender()) } }
                }
                #expect(world.wire.sent.count == number)
            }
            world.clock.advance(day + 1)
        }
    }

    @Test func approvalsAndMessagesExpire() async throws {
        try await world.run { outbox, _ in
            // The approval holds for less than 15 minutes.
            let good = try await outbox.submitAndApprove(makeSubmission(1))
            world.clock.advance(15 * minute - 1)
            _ = try await outbox.send(good, through: world.sender())
            let late = try await outbox.submitAndApprove(makeSubmission(2))
            world.clock.advance(15 * minute)
            #expect(outbox.items().isEmpty)
            let error = await outbox.refusalOfSending(late, world.sender())
            #expect(error == .expired)
            #expect(world.recorder.records.last?.result == .refused(.expired))

            // A message waits for less than a day. The date changes nothing.
            let waiting = try await outbox.submit(makeSubmission(3)).id
            let digest = try #require(outbox.items().first).digest
            world.clock.setWall(error: -400 * 86_400)
            world.clock.advance(day)
            let approval = await outbox.refusalOfApproving(waiting, digest)
            #expect(approval == .expired)
            let expired = await outbox.removeExpired()
            #expect(expired == [.init(id: waiting, submitter: try makeSubmitter())])
            #expect(world.recorder.steps.last == "expire done")
            #expect(world.wire.sent.count == 1)
        }
    }

    /// It expires, or is taken back, while the approval is being recorded.
    @Test func theApprovalIsCheckedAgainAfterItsRecord() async throws {
        try await world.run { outbox, _ in
            let first = try await outbox.submit(makeSubmission(1)).id
            let digest = try #require(outbox.items().first).digest
            world.recorder.meanwhile { [world] in if $0.action.shortName == "approve" { world.clock.advance(day) } }
            let error = await outbox.refusalOfApproving(first, digest)
            #expect(error == .expired)
            world.recorder.meanwhile(nil)

            let second = try await outbox.submit(makeSubmission(2)).id
            let other = try #require(outbox.items().first).digest
            world.recorder.meanwhile { record in
                if record.action.shortName == "approve" { _ = try? await outbox.cancel(second, by: try .init("support")) }
            }
            let gone = await outbox.refusalOfApproving(second, other)
            #expect(gone == .notFound)
        }
    }

    // MARK: Roles

    @Test func aRoleWithoutApprovalStillTakesEveryOtherStep() async throws {
        world.authorities["support"] = try exempt(["bob@example.com", "cat@example.com"])
        try await world.run { outbox, ledger in
            let other = await outbox.refusalOfSubmitting(makeSubmission(to: ["eve@example.com"]))
            #expect(other == .role(.recipientNotAllowed(position: 0)))
            let hidden = await outbox.refusalOfSubmitting(makeSubmission(bcc: ["eve@example.com"]))
            #expect(hidden == .role(.recipientNotAllowed(position: 1)))

            let (id, status) = try await outbox.submit(makeSubmission())
            #expect(status == .ready)
            _ = try await outbox.send(id, through: world.sender())
            #expect(world.recorder.steps == ["submit refused", "submit refused", "submit allowed", "send allowed", "send done"])
            let counted = try await ledger.status().countedToday
            #expect(counted == 1)

            // It must go out soon as well.
            let late = try await outbox.submit(makeSubmission(2)).id
            world.clock.advance(15 * minute)
            let error = await outbox.refusalOfSending(late, world.sender())
            #expect(error == .expired)
        }
    }

    /// What can change, and the refusal it leads to.
    static let changes: [(String, OutboxRefusal)] = [
        ("revoked", .notAuthorized), ("recipient", .role(.recipientNotAllowed(position: 0))), ("no send", .role(.actionNotGranted(.send))),
        ("account", .role(.otherAccount)), ("replies", .role(.notAReply)),
    ]

    private static func change(_ name: String, _ authorities: Authorities) throws {
        authorities["support"] = switch name {
        case "revoked": nil
        case "recipient": try makeAuthority(try makeRole(to: ["cat@example.com"]))
        case "account": try makeAuthority(try makeRole(account: "home"))
        case "replies": try makeAuthority(try makeRole(repliesOnly: true))
        default:
            try makeAuthority(try Role(
                name: "reader", account: try AccountName("work"), actions: [.headers], folders: .any, people: .anyone, age: .any, sending: nil))
        }
    }

    /// The change comes before sending, while the last record is written, and right before the final dot.
    @Test(arguments: changes) func aChangedRoleCountsUntilTheEnd(_ name: String, _ expected: OutboxRefusal) async throws {
        try await world.run { outbox, _ in
            for (number, moment) in ["submitted", "approved", "recorded", "sending"].enumerated() {
                world.authorities["support"] = try makeAuthority(try makeRole())
                let id = try await outbox.submit(makeSubmission(number)).id
                if moment == "submitted" { try Self.change(name, world.authorities) }
                try await outbox.approveAsOwner(id)
                if moment == "approved" { try Self.change(name, world.authorities) }
                let sender = world.sender()
                world.recorder.meanwhile { [world] record in
                    if moment == "recorded", record.action.shortName == "send" { try? Self.change(name, world.authorities) }
                }
                sender.beforeDot = { [world] in if moment == "sending" { try? Self.change(name, world.authorities) } }
                if moment == "sending" {
                    let report = try await outbox.send(id, through: sender)
                    #expect(report == .init(delivery: .notSent(.heldBack), heldBack: expected, isRecorded: true))
                    #expect(world.recorder.steps.last == "send failed")
                } else {
                    let error = await outbox.refusalOfSending(id, sender)
                    #expect(error == expected, "\(moment)")
                    #expect(sender.callCount == 0)
                    #expect(world.recorder.steps.last == "send refused")
                }
                world.recorder.meanwhile(nil)
                #expect(outbox.items().isEmpty)
            }
            #expect(world.wire.sent.isEmpty)
        }
    }

    @Test func losingTheExemptionNeedsAnApproval() async throws {
        world.authorities["support"] = try exempt()
        try await world.run { outbox, _ in
            let id = try await outbox.submit(makeSubmission(1)).id
            world.authorities["support"] = try makeAuthority(try makeRole())
            let error = await outbox.refusalOfSending(id, world.sender())
            #expect(error == .approvalNowNeeded)

            // The other way round, the message still waits for the owner.
            let waiting = try await outbox.submit(makeSubmission(2)).id
            world.authorities["support"] = try exempt()
            let other = await outbox.refusalOfSending(waiting, world.sender())
            #expect(other == .notApproved)
            #expect(world.wire.sent.isEmpty)
        }
    }

    @Test func aThreadNeedsTheMessageItAnswers() async throws {
        try await world.run { outbox, _ in
            var message = makeSubmission().message
            message.thread = ReplyThread(parent: try MessageID("<parent@example.com>"))
            let error = await outbox.refusalOfSubmitting(Submission(submitter: try makeSubmitter(), message: message, stamp: try makeStamp(1), operation: makeOperation()))
            #expect(error == .threadWithoutReply)
        }
    }

    // MARK: Limits, ledger and stop switch

    @Test func theStopSwitchHoldsBackApprovedMessages() async throws {
        try await world.run { outbox, ledger in
            let first = try await outbox.submitAndApprove(makeSubmission(1))
            let second = try await outbox.submitAndApprove(makeSubmission(2))
            let sender = world.sender()
            sender.beforeDot = { try? await ledger.stop() }
            let report = try await outbox.send(first, through: sender)
            #expect(report == .init(delivery: .notSent(.heldBack), heldBack: .ledger(.stopped), isRecorded: true))
            let error = await outbox.refusalOfSending(second, world.sender())
            #expect(error == .ledger(.stopped))
            let new = await outbox.refusalOfSubmitting(makeSubmission(3))
            #expect(new == .ledger(.stopped))
            // Nothing was kept for later.
            try await ledger.resume()
            #expect(outbox.items().isEmpty)
            #expect(world.wire.sent.isEmpty)
        }
    }

    @Test func overALimitIsRefusedAndNeverQueued() async throws {
        world.authorities["support"] = try makeAuthority(try makeRole(limits: Limits(message: 2, hour: 2)))
        try await world.run { outbox, _ in
            var ids: [OutboxID] = []
            for number in 1...3 { ids.append(try await outbox.submitAndApprove(makeSubmission(number))) }
            for id in ids.prefix(2) { _ = try await outbox.send(id, through: world.sender()) }
            let error = await outbox.refusalOfSending(ids[2], world.sender())
            #expect(error == .ledger(.overLimit(.agentHour)))
            // An agent hears it at once, so the owner isn't asked in vain.
            let new = await outbox.refusalOfSubmitting(makeSubmission(4))
            #expect(new == .ledger(.overLimit(.agentHour)))
            world.clock.advance(hour + 1)
            let later = await outbox.refusalOfSending(ids[2], world.sender())
            #expect(later == .notFound)
            #expect(world.wire.sent.count == 2)
        }
    }

    @Test func withoutTheLedgerNothingIsSent() async throws {
        try await world.run { outbox, _ in
            let id = try await outbox.submitAndApprove(makeSubmission(1))
            world.disk.set { $0.room = 0 }
            let error = await outbox.refusalOfSending(id, world.sender())
            #expect(error == .ledger(.ledger(.system(.write, code: ENOSPC))))
            world.disk.reset()
            #expect(world.wire.sent.isEmpty)

            // The disk fills up while the message goes out.
            let second = try await outbox.submitAndApprove(makeSubmission(2))
            let sender = world.sender()
            sender.afterDot = { [world] in world.disk.set { $0.room = 0 } }
            let report = try await outbox.send(second, through: sender)
            #expect(report == .init(delivery: .sent, heldBack: nil, isRecorded: false))
            world.disk.reset()
            let again = await outbox.refusalOfSubmitting(makeSubmission(2))
            #expect(again == .ledger(.alreadyTried(.sent)))
        }
    }

    // MARK: The audit log

    @Test func withoutARecordNoStepIsTaken() async throws {
        try await world.run { outbox, ledger in
            world.recorder.fail(inCalls: 1)
            let submitted = await outbox.refusalOfSubmitting(makeSubmission())
            #expect(submitted == .notRecorded(.notAccepted))
            #expect(outbox.items().isEmpty)

            let id = try await outbox.submit(makeSubmission()).id
            let digest = try #require(outbox.items().first).digest
            world.recorder.fail(inCalls: 1)
            let approved = await outbox.refusalOfApproving(id, digest)
            #expect(approved == .notRecorded(.notAccepted))
            #expect(outbox.items().first?.status == .waitingForApproval)

            try await outbox.approveAsOwner(id)
            world.recorder.fail(inCalls: 1)
            let sender = world.sender()
            let sent = await outbox.refusalOfSending(id, sender)
            #expect(sent == .notRecorded(.notAccepted))
            #expect(sender.callCount == 0)
            let counted = try await ledger.status().countedToday
            #expect(counted == 0)

            // The result can't be recorded: what happened has happened.
            let last = try await outbox.submitAndApprove(makeSubmission(2))
            world.recorder.fail(inCalls: 2)
            let report = try await outbox.send(last, through: sender)
            #expect(report == .init(delivery: .sent, heldBack: nil, isRecorded: false))
        }
    }

    @Test func eachOutcomeIsWrittenDown() async throws {
        let cases: [(Delivery, AuditRecord.Result, SendOutcome)] = [
            (.sent, .done, .sent), (.unknown, .unknown, .unknown), (.notSent(.serverRefused), .failed(.mailServerRefused), .notSent),
            (.notSent(.serverUnavailable), .failed(.mailServerUnavailable), .notSent), (.notSent(.badMessage), .failed(.unreadable), .notSent),
        ]
        try await world.run { outbox, ledger in
            for (number, (delivery, result, outcome)) in cases.enumerated() {
                let id = try await outbox.submitAndApprove(makeSubmission(number))
                let sender = world.sender(delivery)
                // Written before goodbye, which may take long.
                sender.atQuit = { [world] in #expect(world.recorder.records.last?.result == result) }
                let report = try await outbox.send(id, through: sender)
                #expect(report.delivery == delivery)
                // Gone in every case, so nothing is tried again.
                #expect(outbox.items().isEmpty)
                let again = await outbox.refusalOfSubmitting(makeSubmission(number))
                #expect(again == (outcome == .notSent ? nil : .ledger(.alreadyTried(outcome))))
                // The same message needs a new approval.
                #expect(outbox.items().map(\.status) == (outcome == .notSent ? [.waitingForApproval] : []))
                for item in outbox.items() { _ = try await outbox.reject(item.id, by: nil) }
            }
            let status = try await ledger.status()
            #expect(status.countedToday == cases.count)
            #expect(status.unknown.count == 1)
        }
    }

    // MARK: Taking back

    @Test func agentsTakeBackOnlyTheirOwn() async throws {
        try await world.run { outbox, _ in
            let support = try AuditRecord.AgentName("support"), eve = try AuditRecord.AgentName("eve")
            let id = try await outbox.submit(makeSubmission(1)).id
            var refusal: OutboxRefusal?
            do throws(OutboxRefusal) { _ = try await outbox.cancel(id, by: eve) } catch { refusal = error }
            #expect(refusal == .notFound)
            let removed = try await outbox.cancel(id, by: support)
            #expect(removed == .removed)

            let second = try await outbox.submitAndApprove(makeSubmission(2))
            // It holds even if it can't be recorded.
            world.recorder.fail()
            let rejected = try await outbox.reject(second, by: nil)
            world.recorder.fail(false)
            #expect(rejected == .removed)
            let sending = await outbox.refusalOfSending(second, world.sender())
            #expect(sending == .notFound)

            let third = try await outbox.submitAndApprove(makeSubmission(3))
            let sender = world.sender()
            sender.beforeDot = {
                let before = world.recorder.records.count
                for _ in 0..<3 {
                    let answer = try? await outbox.cancel(third, by: support)
                    #expect(answer == .beingSent)
                }
                // Written down once.
                #expect(world.recorder.records.count == before + 1)
            }
            let report = try await outbox.send(third, through: sender)
            #expect(report.heldBack == .cancelled)
            #expect(world.wire.sent.isEmpty)
        }
    }

    /// Their person may not use PhotonMail any more.
    @Test func allMessagesOfAnAccountCanBeDroppedAtOnce() async throws {
        let person = try AuditRecord.Person(name: "Ann", issuer: "https://id.example.com", subject: "ann-1")
        try await world.run { outbox, ledger in
            let (waiting, ready, sending) = (Reports(), Reports(), Reports())
            _ = try await outbox.submit(makeSubmission(1, report: waiting.add))
            let second = try await outbox.submit(makeSubmission(2, report: ready.add)).id
            let third = try await outbox.submit(makeSubmission(3, report: sending.add)).id
            for id in [second, third] { try await outbox.approveAsOwner(id) }
            #expect(outbox.removeAll(in: [try .init("other")]).isEmpty && outbox.items().count == 3)

            let sender = world.sender()
            sender.beforeDot = {
                let dropped = outbox.removeAll(in: [try! .init("work")])
                #expect(dropped.count == 3)
                await outbox.record(dropped, of: person)
            }
            #expect(try await outbox.send(third, through: sender).heldBack == .cancelled)
            #expect(world.wire.sent.isEmpty && outbox.items().isEmpty)
            #expect(waiting.list == [.ended(.rejected)] && ready.list == [.ready(second), .ended(.rejected)])
            #expect(sending.list == [.ready(third), .ended(.rejected)])
            let records = world.recorder.records.filter { $0.action.shortName == "drop" }
            #expect(records.count == 3 && records.allSatisfy { $0.person == person && $0.digest != nil })
        }
    }

    /// The token is revoked and the account is cleared while a message is being taken in. It doesn't stay behind.
    @Test func aMessageThatComesTooLateDoesNotStay() async throws {
        try await world.run { outbox, _ in
            world.recorder.meanwhile { [authorities = world.authorities] _ in
                authorities["support"] = nil
                #expect(outbox.removeAll(in: [try! .init("work")]).isEmpty)
            }
            await #expect(throws: OutboxRefusal.notAuthorized) { _ = try await outbox.submit(makeSubmission()) }
            #expect(outbox.items().isEmpty)
        }
    }

    // MARK: What the submitter hears

    @Test func eachMessageHasOneEnding() async throws {
        let support = try AuditRecord.AgentName("support")
        try await world.run { outbox, ledger in
            func submit(_ number: Int, isReady: Bool = true) async throws -> (OutboxID, Reports) {
                let reports = Reports()
                let id = try await outbox.submit(makeSubmission(number, report: reports.add)).id
                #expect(reports.list.isEmpty)
                if isReady {
                    try await outbox.approveAsOwner(id)
                    #expect(reports.list == [.ready(id)])
                }
                return (id, reports)
            }

            for (number, (delivery, ending)) in [(Delivery.sent, Progress.Ending.sent), (.unknown, .unknown), (.notSent(.serverRefused), .notSent)].enumerated() {
                let (id, reports) = try await submit(number)
                let sender = world.sender(delivery)
                // The log has the result by then.
                sender.atQuit = { #expect(reports.list.count == 1) }
                _ = try await outbox.send(id, through: sender)
                #expect(reports.list == [.ready(id), .ended(ending)])
            }

            let (cancelled, first) = try await submit(10, isReady: false)
            _ = try await outbox.cancel(cancelled, by: support)
            #expect(first.list == [.ended(.cancelled)])
            let (rejected, second) = try await submit(11, isReady: false)
            _ = try await outbox.reject(rejected, by: nil)
            #expect(second.list == [.ended(.rejected)])
            _ = try? await outbox.cancel(rejected, by: support)
            #expect(second.list.count == 1)

            // On its way. The first one who wants it back counts.
            for (number, isOwner) in [(12, false), (13, true)] {
                let (id, reports) = try await submit(number)
                let sender = world.sender()
                sender.beforeDot = {
                    if isOwner { _ = try? await outbox.reject(id, by: nil) }
                    _ = try? await outbox.cancel(id, by: support)
                    #expect(reports.list.count == 1)
                }
                _ = try await outbox.send(id, through: sender)
                #expect(reports.list == [.ready(id), .ended(isOwner ? .rejected : .cancelled)])
            }

            // Too late: the server has it.
            let (late, third) = try await submit(14)
            let sender = world.sender()
            sender.afterDot = { _ = try? await outbox.cancel(late, by: support) }
            _ = try await outbox.send(late, through: sender)
            #expect(third.list == [.ready(late), .ended(.sent)])

            // Expired when it was to be sent, and when it was looked for.
            let (old, fourth) = try await submit(15), (older, fifth) = try await submit(16)
            world.clock.advance(15 * minute)
            let refusal = await outbox.refusalOfSending(old, world.sender())
            #expect(refusal == .expired)
            #expect(fourth.list == [.ready(old), .ended(.expired)])
            await outbox.removeExpired()
            #expect(fifth.list == [.ready(older), .ended(.expired)])

            // Held back without a connection, and refused at once.
            let (stopped, sixth) = try await submit(17)
            try await ledger.stop()
            _ = await outbox.refusalOfSending(stopped, world.sender())
            #expect(sixth.list == [.ready(stopped), .ended(.notSent)])
            let none = Reports()
            _ = await outbox.refusalOfSubmitting(makeSubmission(18, report: none.add))
            #expect(none.list.isEmpty)
        }
    }

    @Test func aMessageWithoutApprovalIsReadyAtOnce() async throws {
        world.authorities["support"] = try exempt()
        try await world.run { outbox, _ in
            let reports = Reports()
            let id = try await outbox.submit(makeSubmission(report: reports.add)).id
            #expect(reports.list == [.ready(id)])
        }
    }

    // MARK: Memory

    @Test func placesAreLimitedAndGivenBack() async throws {
        var settings = MessageOutbox.Settings()
        (settings.messages, settings.messagesPerAgent) = (3, 2)
        world.authorities["other"] = try makeAuthority(try makeRole())
        world.authorities["third"] = try makeAuthority(try makeRole())
        try await world.run(settings) { outbox, _ in
            let first = try await outbox.submit(makeSubmission(1)).id
            _ = try await outbox.submit(makeSubmission(2))
            let tooMany = await outbox.refusalOfSubmitting(makeSubmission(3))
            #expect(tooMany == .tooManyWaiting)
            _ = try await outbox.submit(makeSubmission(4, from: "other"))
            let full = await outbox.refusalOfSubmitting(makeSubmission(5, from: "third"))
            #expect(full == .tooManyWaiting)

            // Each way out frees the place, also a refusal in the middle of taking a message in.
            _ = try await outbox.cancel(first, by: try .init("support"))
            for _ in 0..<5 {
                let twice = await outbox.refusalOfSubmitting(makeSubmission(2))
                #expect(twice == .alreadyWaiting)
            }
            let sent = try await outbox.submitAndApprove(makeSubmission(3))
            _ = try await outbox.send(sent, through: world.sender())
            _ = try await outbox.submit(makeSubmission(6))
            world.clock.advance(day)
            for number in 7...8 { _ = try await outbox.submit(makeSubmission(number)) }
            #expect(outbox.items().count == 2)
        }
    }

    @Test func bytesAreLimited() async throws {
        var settings = MessageOutbox.Settings()
        (settings.bytes, settings.bytesPerAgent) = (5000, 3000)
        world.authorities["other"] = try makeAuthority(try makeRole())
        world.authorities["third"] = try makeAuthority(try makeRole())
        // About 75 bytes a line, and 300 of header.
        let line = String(repeating: "word ", count: 14) + "end\n"
        let tests: [(lines: Int, agent: String, error: OutboxRefusal?)] = [
            (50, "support", .tooManyWaiting), (25, "support", nil), (25, "support", .tooManyWaiting), (25, "other", nil), (25, "third", .tooManyWaiting),
        ]
        try await world.run(settings) { outbox, _ in
            for (number, test) in tests.enumerated() {
                let error = await outbox.refusalOfSubmitting(makeSubmission(number, text: String(repeating: line, count: test.lines), from: test.agent))
                #expect(error == test.error, "\(number)")
            }
        }
    }

    // MARK: Crashes

    /// The program ends at every call that reaches the disk while sending. Then it starts again, and the
    /// agent and the owner do the same again with the same bytes.
    @Test func aCrashAtAnyPointNeverSendsTwice() async throws {
        var crashes = 0, repeats = 0, unknowns = 0
        for call in 1...200 {
            let world = try OutboxWorld()
            let calls = try await world.run { outbox, _ in
                let id = try await outbox.submitAndApprove(makeSubmission())
                let start = world.disk.callCount
                world.disk.plan(.crash(after: 40), inCalls: call)
                _ = await outbox.refusalOfSending(id, world.sender())
                return world.disk.callCount - start
            }
            let first = world.wire.sent.count
            if world.disk.isDead { crashes += 1 }
            world.disk.reset()
            try await world.run { outbox, _ in
                // Nothing survives a restart, so nothing is sent by itself.
                #expect(outbox.items().isEmpty)
                do throws(OutboxRefusal) {
                    let id = try await outbox.submitAndApprove(makeSubmission())
                    _ = try await outbox.send(id, through: world.sender())
                    #expect(first == 0, "call \(call)")
                    repeats += 1
                } catch {
                    #expect(error == .ledger(.alreadyTried(.unknown)) || error == .ledger(.alreadyTried(.sent)), "call \(call)")
                    if error == .ledger(.alreadyTried(.unknown)) { unknowns += 1 }
                }
            }
            #expect(world.wire.sent.count <= 1, "call \(call)")
            if calls < call { break }
            #expect(call < 200)
        }
        #expect(crashes > 3 && repeats > 0 && unknowns > 0)
    }

    @Test func aRestartDropsEverything() async throws {
        let id = try await world.run { outbox, _ in
            _ = try await outbox.submit(makeSubmission(1))
            return try await outbox.submitAndApprove(makeSubmission(2))
        }
        try await world.run { outbox, _ in
            #expect(outbox.items().isEmpty)
            let error = await outbox.refusalOfSending(id, world.sender())
            #expect(error == .notFound)
        }
        #expect(world.wire.sent.isEmpty)
    }
}

/// Apart, because the long loop needs about a minute, and more on a busy machine.
@Suite(.timeLimit(.minutes(5))) struct OutboxFloodTests {
    let world: OutboxWorld

    init() throws { world = try OutboxWorld() }

    private func exempt() throws -> SendAuthority { try makeAuthority(try makeRole(.never, to: ["bob@example.com"])) }

    @Test func aHundredThousandRecipientsAreRefusedAtOnce() async throws {
        world.authorities["exempt"] = try exempt()
        let many = Array(repeating: try mailbox("bob@example.com"), count: 100_000)
        try await world.run { outbox, _ in
            for agent in ["support", "exempt"] {
                let submission = Submission(
                    submitter: try makeSubmitter(agent),
                    message: OutgoingMessage(from: try mailbox("ann@example.com"), bcc: many, subject: "Hi", text: "Hi"), stamp: try makeStamp(1),
                    operation: makeOperation())
                let error = await outbox.refusalOfSubmitting(submission)
                #expect(error == .role(.tooManyRecipients(limit: 10)))
            }
            #expect(outbox.items().isEmpty)
        }
    }

    /// An agent in a loop, whose role needs no approval.
    @Test func aHundredThousandSubmissionsStayWithinTheLimits() async throws {
        world.authorities["support"] = try exempt()
        try await world.run { outbox, ledger in
            var refusals = 0
            let sender = world.sender()
            for number in 0..<100_000 {
                do throws(OutboxRefusal) {
                    let id = try await outbox.submit(makeSubmission(number)).id
                    _ = try await outbox.send(id, through: sender)
                } catch { refusals += 1 }
            }
            #expect(world.wire.sent.count == 20)
            #expect(refusals == 99_980)
            let status = try await ledger.status()
            #expect(status.stop == .limits)
        }
    }

    /// At the same time, with a role that needs approval.
    @Test func manySubmissionsAtOnceStayWithinTheirPlaces() async throws {
        try await world.run { outbox, _ in
            await withTaskGroup(of: Void.self) { group in
                for number in 0..<2000 { group.addTask { _ = await outbox.refusalOfSubmitting(makeSubmission(number)) } }
            }
            #expect((1...10).contains(outbox.items().count))
        }
    }
}
