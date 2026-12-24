import MailCore

/// One line of the ledger's file. Times without a comment are the ledger's own, in milliseconds.
enum LedgerRecord: Sendable, Hashable {
    struct Start: Sendable, Hashable {
        /// Random, made with the ledger.
        var ledger: [UInt8]
        /// Goes up each time the file is written anew.
        var generation: Int64
        var nextID: Int64
        var time: Int64
        /// The clock's reading at `time`.
        var boot: [UInt8]
        var elapsed: Int64
        /// How many lines after this one were written together with it.
        var lineCount: Int64
        /// Made with the ledger and never changed. `nil` only in a file of the first version.
        var secret: LedgerSecret?
    }

    struct Permit: Sendable, Hashable {
        var id: Int64
        var time: Int64
        /// Seconds since 1970, for showing.
        var wall: Int64
        var count: Int64
        var digest: MessageDigest
        var agent: [UInt8]
        var account: [UInt8]
        /// `nil` only for a permit from a file of the first version.
        var operation: SubmittedOperation?
    }

    case start(Start)
    case permit(Permit)
    case end(id: Int64, time: Int64, SendOutcome)
    /// A request over a limit.
    case hit(time: Int64)
    case stop(time: Int64, StopReason)
    case resume(time: Int64)
    /// Nothing but the time, so that a restart of the machine doesn't lose it.
    case time(Int64)
}

/// The text of a record: its length in four digits, its fields, and a checksum, separated by spaces.
///
///     0112 end 17 86400000 sent 5f0c…
///
/// The checksum is SHA-256 of the checksum before it and the text up to here. So a line that is changed,
/// missing or in another place is noticed. It is no protection from somebody who wants to forge one.
enum LedgerText {
    typealias Checksum = SIMD8<UInt32>

    /// Longer than any line can get.
    static let lineLimit = 1024
    private static let version = "photonmail-ledger-2"
    /// Had no secret and no operations. It can still be read, and the next file is one of the new version.
    private static let firstVersion = "photonmail-ledger-1"
    private static let checksumLength = 64
    /// The length and the space after it.
    private static let prefixLength = 5
    /// Numbers stay below this, so adding two never overflows.
    private static let numberLimit: Int64 = 1 << 60

    static func line(_ record: LedgerRecord, after checksum: inout Checksum) -> [UInt8] {
        let fields: [String] = switch record {
        case .start(let start):
            [start.secret == nil ? firstVersion : version, hex(start.ledger), "\(start.generation)", "\(start.nextID)", "\(start.time)",
             hex(start.boot), "\(start.elapsed)", "\(start.lineCount)"] + (start.secret.map { [SHA256.hex($0.reveal())] } ?? [])
        case .permit(let permit):
            ["permit", "\(permit.id)", "\(permit.time)", "\(max(0, permit.wall))", "\(permit.count)",
             SHA256.hex(permit.digest.words), hex(permit.agent), hex(permit.account)]
                + (permit.operation.map { [SHA256.hex($0.id), SHA256.hex($0.content), "\(max(0, $0.submitted))"] } ?? [])
        case .end(let id, let time, let outcome): ["end", "\(id)", "\(time)", outcome.rawValue]
        case .hit(let time): ["hit", "\(time)"]
        case .stop(let time, let reason): ["stop", "\(time)", reason.rawValue]
        case .resume(let time): ["resume", "\(time)"]
        case .time(let time): ["time", "\(time)"]
        }
        let text = Array((fields.joined(separator: " ") + " ").utf8)
        let length = prefixLength + text.count + checksumLength + 1
        precondition(length <= lineLimit)
        let digits = String(length)
        let line = Array((String(repeating: "0", count: 4 - digits.count) + digits + " ").utf8) + text
        checksum = SHA256.digest(SHA256.bytes(checksum) + line)
        return line + Array(SHA256.hex(checksum).utf8) + [0x0A]
    }

    enum Next {
        case record(LedgerRecord)
        /// The rest is the beginning of a line. The program or the machine stopped while writing it.
        case cutShort
        case damaged
    }

    /// Reads the line at the start of `bytes`, which aren't empty, and removes it.
    static func next(in bytes: inout ArraySlice<UInt8>, after checksum: inout Checksum) -> Next {
        // The length tells a line cut short from a line whose end was changed.
        let digits = bytes.prefix(4)
        guard digits.allSatisfy({ (0x30...0x39).contains($0) }) else { return .damaged }
        guard digits.count == 4 else { return .cutShort }
        let length = digits.reduce(0) { $0 * 10 + Int($1 - 0x30) }
        guard length > prefixLength + checksumLength + 1, length <= lineLimit else { return .damaged }
        let line = bytes.prefix(length)
        guard line.count >= length - 1 else {
            return line.allSatisfy({ (0x20...0x7E).contains($0) }) ? .cutShort : .damaged
        }
        // Only the line end may be missing: then everything else is there, and it counts.
        guard line.count == length - 1 || line.last == 0x0A else { return .damaged }
        let textEnd = line.startIndex + length - 1 - checksumLength
        let expected = SHA256.digest(SHA256.bytes(checksum) + line[..<textEnd])
        guard SHA256.words(hex: line[textEnd..<(textEnd + checksumLength)]) == expected,
              let record = record(line[(line.startIndex + prefixLength)..<(textEnd - 1)])
        else { return .damaged }
        checksum = expected
        bytes = bytes.dropFirst(length)
        return .record(record)
    }

    private static func record(_ text: ArraySlice<UInt8>) -> LedgerRecord? {
        let fields = text.split(separator: 0x20, omittingEmptySubsequences: false)
        func number(_ index: Int) -> Int64? {
            guard (1...19).contains(fields[index].count) else { return nil }
            var value: Int64 = 0
            for byte in fields[index] {
                guard (0x30...0x39).contains(byte), value < numberLimit / 10 else { return nil }
                value = value * 10 + Int64(byte - 0x30)
            }
            return value
        }
        guard let name = fields.first.map({ String(decoding: $0, as: UTF8.self) }) else { return nil }
        switch (name, fields.count) {
        case (firstVersion, 8), (version, 9):
            guard let ledger = bytes(hex: fields[1]), let generation = number(2), let nextID = number(3), let time = number(4),
                  let boot = bytes(hex: fields[5]), let elapsed = number(6), let lineCount = number(7) else { return nil }
            var secret: LedgerSecret?
            if name == version {
                guard let words = SHA256.words(hex: fields[8]) else { return nil }
                secret = LedgerSecret(words)
            }
            return .start(.init(
                ledger: ledger, generation: generation, nextID: nextID, time: time, boot: boot, elapsed: elapsed,
                lineCount: lineCount, secret: secret))
        case ("permit", 8), ("permit", 11):
            guard let id = number(1), let time = number(2), let wall = number(3), let count = number(4),
                  let digest = SHA256.words(hex: fields[5]), let agent = bytes(hex: fields[6]),
                  let account = bytes(hex: fields[7]) else { return nil }
            var operation: SubmittedOperation?
            if fields.count > 8 {
                guard let id = SHA256.words(hex: fields[8]), let content = SHA256.words(hex: fields[9]), let submitted = number(10)
                else { return nil }
                operation = SubmittedOperation(id: id, content: content, submitted: submitted)
            }
            return .permit(.init(
                id: id, time: time, wall: wall, count: count, digest: MessageDigest(digest), agent: agent, account: account,
                operation: operation))
        case ("end", 4):
            guard let id = number(1), let time = number(2),
                  let outcome = SendOutcome(rawValue: String(decoding: fields[3], as: UTF8.self)) else { return nil }
            return .end(id: id, time: time, outcome)
        case ("stop", 3):
            guard let time = number(1), let reason = StopReason(rawValue: String(decoding: fields[2], as: UTF8.self))
            else { return nil }
            return .stop(time: time, reason)
        case ("hit", 2): return number(1).map { .hit(time: $0) }
        case ("resume", 2): return number(1).map { .resume(time: $0) }
        case ("time", 2): return number(1).map { .time($0) }
        default: return nil
        }
    }

    private static func hex(_ bytes: [UInt8]) -> String {
        let digits = Array("0123456789abcdef".utf8)
        return String(decoding: bytes.flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] }, as: UTF8.self)
    }

    private static func bytes(hex text: ArraySlice<UInt8>) -> [UInt8]? {
        guard text.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        var high: UInt8?
        for byte in text {
            let digit: UInt8
            switch byte {
            case 0x30...0x39: digit = byte - 0x30
            case 0x61...0x66: digit = byte - 0x61 + 10
            default: return nil
            }
            if let first = high {
                bytes.append(first << 4 | digit)
                high = nil
            } else {
                high = digit
            }
        }
        return bytes
    }
}
