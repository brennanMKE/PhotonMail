import AuditLog
import HTTPCore
import Synchronization

/// Counts recipients before anything is sent, holds the limits, and can stop all sending.
///
/// A message may go out only with a ``SendPermit``, which exists only after its recipients are on the
/// disk. Whatever goes wrong here means that nothing is sent. docs/SEND-LEDGER.md has the reasons.
///
/// ``run()`` owns the file. All other calls wait for it and for the disk, so an HTTP handler must never
/// make one. Use one ledger for the whole service: two would each allow the ceiling.
package final class SendLedger: Sendable {
    /// How many calls may wait.
    static let waitingLimit = 64

    private enum Command: Sendable {
        case check(PermitRequest, CheckedContinuation<SendRefusal?, Never>)
        case request(PermitRequest, CheckedContinuation<Result<Int64, SendRefusal>, Never>)
        case end(Int64, SendOutcome, CheckedContinuation<Result<Void, LedgerError>, Never>)
        case stop(CheckedContinuation<Result<Void, LedgerError>, Never>)
        /// Cancels the requests to stop up to this number.
        case resume(upTo: UInt64, CheckedContinuation<Result<Void, LedgerError>, Never>)
        case status(CheckedContinuation<Result<LedgerStatus, LedgerError>, Never>)
        /// Only so that dropped permits are written down soon.
        case wake
    }

    /// What must be known at once, without waiting for the task.
    private struct Signals: Sendable {
        /// The ledger works, and the switch in it is off.
        var isReady = false
        var hasEnded = false
        var stopRequests: UInt64 = 0
        var resumedUpTo: UInt64 = 0
        /// Permits that ended without a command for it. Never more than there are open permits.
        var ended: [Int64: SendOutcome] = [:]

        var isStopRequested: Bool { stopRequests > resumedUpTo }
    }

    private let commands = BoundedAsyncQueue<Command>(capacity: waitingLimit)
    private let signals = Mutex(Signals())
    /// Used by one call at a time, always on a thread for blocking work, so nobody waits for this lock.
    private let file: Mutex<LedgerFile>

    /// - Parameter folder: for the ledger alone. It must exist, belong to this user and have mode 0700.
    package convenience init(folder: String) {
        self.init(folder: folder, calls: SystemFileCalls(), clock: .system)
    }

    init(folder: String, calls: any LedgerFileCalls, clock: LedgerClock) {
        file = Mutex(LedgerFile(path: folder, calls: calls, clock: clock))
    }

    /// Makes an empty ledger. **Only for the owner's setup,** because an empty ledger has the whole budget.
    ///
    /// The program must never call it when a ledger is missing: somebody may have deleted it. It throws
    /// if there is a ledger, even a damaged one.
    package static func create(folder: String) async throws(LedgerError) {
        try await blocking { () throws(LedgerError) in
            var file = LedgerFile(path: folder, calls: SystemFileCalls(), clock: .system)
            try file.create()
        }
    }

    /// Reads the secret for operation IDs, and what was sent before. Call it once, before ``run()`` and before any
    /// command is accepted. It locks the folder.
    ///
    /// If it throws, send nothing in this run of the program, even if the ledger works later: without the secret,
    /// a repeated command isn't recognized.
    package func recall() async throws(LedgerError) -> LedgerMemory {
        try await blocking { [self] () throws(LedgerError) in
            try file.withLock { (file) throws(LedgerError) in try file.recall() }
        }
    }

    // MARK: Sending

    /// Why ``permit(for:)`` would refuse now, or `nil`. It counts no recipients and gives no permit, so ask
    /// for the permit all the same. A request over a limit counts for the stop switch, as there.
    package func refusal(of request: PermitRequest) async -> SendRefusal? {
        await withCheckedContinuation { continuation in
            if !commands.trySend(.check(request, continuation)) { continuation.resume(returning: .ledger(.notAccepted)) }
        }
    }

    /// Counts the recipients and returns a permit, or refuses. Never queue a refused message.
    ///
    /// Cancelling the task doesn't stop it. It waits until ``run()`` is called.
    package func permit(for request: PermitRequest) async throws(SendRefusal) -> SendPermit {
        let result = await withCheckedContinuation { continuation in
            if !commands.trySend(.request(request, continuation)) {
                continuation.resume(returning: .failure(.ledger(.notAccepted)))
            }
        }
        return SendPermit(id: try result.get(), request: request, ledger: self)
    }

    fileprivate func end(_ id: Int64, _ outcome: SendOutcome) async throws(LedgerError) {
        let result = await withCheckedContinuation { continuation in
            if !commands.trySend(.end(id, outcome, continuation)) { continuation.resume(returning: .failure(.notAccepted)) }
        }
        if case .failure(.notAccepted) = result { note(id, outcome) }
        try result.get()
    }

    fileprivate func note(_ id: Int64, _ outcome: SendOutcome) {
        signals.withLock { $0.ended[id] = outcome }
        // If the queue is full, the next command does it.
        _ = commands.trySend(.wake)
    }

    /// Whether messages with a permit may still go out.
    fileprivate var allowsSending: Bool {
        signals.withLock { $0.isReady && !$0.hasEnded && !$0.isStopRequested }
    }

    // MARK: The stop switch

    /// Stops all sending at once, also of messages that have a permit but haven't gone out.
    ///
    /// It holds from the call on. If it throws, it isn't on the disk, and a restart might lose it.
    /// The ledger tries again with each later call.
    package func stop() async throws(LedgerError) {
        signals.withLock { $0.stopRequests += 1 }
        let result = await withCheckedContinuation { continuation in
            if !commands.trySend(.stop(continuation)) { continuation.resume(returning: .failure(.notAccepted)) }
        }
        try result.get()
    }

    /// Turns the stop switch off. **Only for the owner:** no agent, and nothing automatic, may cause it.
    ///
    /// Recipients that were counted still count. If it throws, sending stays stopped, and the owner has to
    /// call it again. Only if the program ends right then may it have worked all the same.
    package func resume() async throws(LedgerError) {
        let upTo = signals.withLock { $0.stopRequests }
        let result = await withCheckedContinuation { continuation in
            if !commands.trySend(.resume(upTo: upTo, continuation)) { continuation.resume(returning: .failure(.notAccepted)) }
        }
        try result.get()
    }

    /// For the owner.
    package func status() async throws(LedgerError) -> LedgerStatus {
        let result = await withCheckedContinuation { continuation in
            if !commands.trySend(.status(continuation)) { continuation.resume(returning: .failure(.notAccepted)) }
        }
        return try result.get()
    }

    // MARK: The task

    /// How many calls wait.
    var waitingCount: Int { commands.bufferedCount }

    /// Does the work until the task is cancelled, and then the calls still waiting. Call it once.
    ///
    /// Stop everything that sends before stopping this: a permit without a result becomes unknown.
    package func run() async {
        await withTaskCancellationHandler {
            // At once, because the ledger's time starts when it is opened. An error shows in the next call.
            await perform(.wake)
            while let command = await commands.next() { await perform(command) }
        } onCancel: {
            commands.finish()
        }
        commands.finish()
        let ended = signals.withLock { signals in
            signals.hasEnded = true
            return signals.ended
        }
        await blocking { [self] in
            file.withLock { file in
                file.note(ended)
                file.close()
            }
        }
    }

    private func perform(_ command: Command) async {
        switch command {
        case .check(let request, let continuation):
            continuation.resume(returning: await work { file in
                do throws(SendRefusal) {
                    try file.check(request)
                    return nil
                } catch { return error }
            })
        case .request(let request, let continuation):
            continuation.resume(returning: await work { file in
                do throws(SendRefusal) { return .success(try file.request(request)) } catch { return .failure(error) }
            })
        case .end(let id, let outcome, let continuation):
            continuation.resume(returning: await attempt { file throws(LedgerError) in try file.end(id, outcome) })
        case .stop(let continuation):
            continuation.resume(returning: await attempt { file throws(LedgerError) in try file.prepare() })
        case .resume(let number, let continuation):
            let result = await attempt { file throws(LedgerError) in try file.resume() }
            if case .success = result { signals.withLock { $0.resumedUpTo = max($0.resumedUpTo, number) } }
            continuation.resume(returning: result)
        case .status(let continuation):
            continuation.resume(returning: await attempt { file throws(LedgerError) in try file.status() })
        case .wake:
            _ = await attempt { file throws(LedgerError) in try file.prepare() }
        }
    }

    private func attempt<T: Sendable>(
        _ body: @escaping @Sendable (inout LedgerFile) throws(LedgerError) -> T
    ) async -> Result<T, LedgerError> {
        await work { file in
            do throws(LedgerError) { return .success(try body(&file)) } catch { return .failure(error) }
        }
    }

    /// Runs `body` on a thread that may block. Whatever was signalled before goes first.
    private func work<T: Sendable>(_ body: @escaping @Sendable (inout LedgerFile) -> T) async -> T {
        let (isStopRequested, ended) = signals.withLock { signals in
            defer { signals.ended = [:] }
            return (signals.isStopRequested, signals.ended)
        }
        let (value, isReady) = await blocking { [self] in
            file.withLock { file in
                if isStopRequested { file.requestStop(.owner) }
                file.note(ended)
                let value = body(&file)
                return (value, file.allowsSending)
            }
        }
        signals.withLock { $0.isReady = isReady }
        return value
    }
}

/// The right to send one exact message once. Its recipients are counted already.
///
/// Only the ledger can make one, and it can't be copied. End it with ``finish(_:)`` when the result is
/// known. If it goes out of use without that, the message counts as unknown and is never sent again by
/// itself.
package struct SendPermit: ~Copyable, Sendable {
    package let request: PermitRequest
    private let id: Int64
    private let ledger: SendLedger
    private var isFinished = false

    fileprivate init(id: Int64, request: PermitRequest, ledger: SendLedger) {
        self.id = id
        self.request = request
        self.ledger = ledger
    }

    deinit {
        if !isFinished { ledger.note(id, .unknown) }
    }

    /// Check it right before the last step of sending, and don't take that step if it is `false`. Then the
    /// message is not sent. Doesn't wait.
    package var maySend: Bool { ledger.allowsSending }

    /// Writes down how the send ended. The recipients count in every case.
    ///
    /// If it throws, the result isn't on the disk yet. The ledger tries again with each later call. If
    /// the program ends before that works, the message counts as unknown.
    package consuming func finish(_ outcome: SendOutcome) async throws(LedgerError) {
        isFinished = true
        try await ledger.end(id, outcome)
    }
}
