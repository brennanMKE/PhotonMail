import Auth
import MailCore
import Synchronization

/// Looks at everything that comes back from an identity provider before `SignIn` does.
///
/// **A code and a `state` count once, from when they first arrive, whether or not that worked.** Otherwise somebody with a copied session
/// could have a person sign in for something else: they open the address of their own question in the person's browser, where it
/// fails because it isn't that browser's question. The code in it is still good, and the browser's history has it.
///
/// It also limits how often a provider is asked, because strangers can begin as many sign-ins as they like. People who are signed in
/// have a limit of their own, so strangers can't keep them from approving.
final class CallbackGate: Sendable {
    enum Verdict: Sendable, Equatable { case pass, used, tooMany }

    /// The shortest time that anything is remembered, in seconds. PhotonHTTP gives a sign-in 10 minutes.
    static let memory: Int64 = 15 * 60
    /// In a minute: from one address, from all addresses together, and by one person who is signed in.
    static let perAddress = 30, perMinute = 120, perPerson = 30

    /// Has everything that was added, and with a small chance something that wasn't (a Bloom filter). It has a fixed size, never
    /// forgets, and the fuller it is, the more it takes for known. So a flood can only make it refuse too much.
    private struct Marks {
        private var words: [UInt64]
        private let mask: UInt32

        /// - Parameter bits: a power of two.
        init(bits: Int) { (words, mask) = (Array(repeating: 0, count: bits / 64), UInt32(bits - 1)) }

        func has(_ places: SIMD4<UInt32>) -> Bool {
            places.indices.allSatisfy { words[Int((places[$0] & mask) >> 6)] & (1 << UInt64(places[$0] & 63)) != 0 }
        }

        mutating func add(_ places: SIMD4<UInt32>) {
            for index in places.indices { words[Int((places[index] & mask) >> 6)] |= 1 << UInt64(places[index] & 63) }
        }
    }

    private struct State {
        /// `nil` if there was nothing yet. An entry is in one of the two for at least ``CallbackGate/memory``.
        var current: Marks?
        var previous: Marks?
        var since: Int64 = .min
    }

    private let bits: Int
    /// So that nobody can work out what else would be taken for known.
    private let key: [UInt8]
    private let state = Mutex(State())
    private let addresses = FailureLimiter(maximumFailures: perAddress, window: 60)
    private let everybody = FailureLimiter(maximumFailures: perMinute, window: 60, capacity: 1)
    private let people = FailureLimiter(maximumFailures: perPerson, window: 60)

    /// - Parameter bits: a power of two, at least 64. The standard is 4 MB, twice. With 4 million entries in 15 minutes one in 50 is refused by mistake.
    init(bits: Int = 1 << 25) {
        precondition(bits >= 64 && bits <= 1 << 32 && bits & (bits - 1) == 0)
        self.bits = bits
        var system = SystemRandomNumberGenerator()
        key = (0..<16).map { _ in .random(in: 0 ... .max, using: &system) }
    }

    /// Whether `SignIn` may see this answer. Everything in it counts as used afterwards, whatever the verdict.
    ///
    /// - Parameters:
    ///   - query: as it came.
    ///   - hasAttempt: whether the browser has the cookie of a sign-in in progress.
    ///   - person: who is signed in there, if anybody is.
    ///   - address: of the other machine.
    func check(_ query: String, hasAttempt: Bool, person: PersonID?, address: String?, at time: Int64) -> Verdict {
        let places = Self.values(in: query).map { SHA256.digest(key + $0).lowHalf }
        let isNew = state.withLock { state in
            if state.current == nil || time >= state.since.addingReportingOverflow(Self.memory).partialValue {
                // Whatever is in `current` came before the end of its time, so it has to stay for as long again.
                state.previous = state.current != nil && time - state.since < 2 * Self.memory ? state.current : nil
                (state.current, state.since) = (Marks(bits: bits), time)
            }
            var isNew = true
            for places in places {
                if state.current?.has(places) == true || state.previous?.has(places) == true { isNew = false }
                state.current?.add(places)
            }
            return isNew
        }
        // Without the cookie it leads nowhere, so it isn't counted either.
        guard isNew, hasAttempt else { return .used }

        let (limiter, name) = person.map { (people, "\($0.issuer) \($0.subject)") } ?? (addresses, address ?? "")
        guard limiter.retryAfter(peer: name, now: time) == 0 else { return .tooMany }
        guard person != nil || everybody.retryAfter(peer: nil, now: time) == 0 else { return .tooMany }
        limiter.recordFailure(peer: name, now: time)
        if person == nil { everybody.recordFailure(peer: nil, now: time) }
        return .pass
    }

    /// Every `code` and `state` in a query, each with a letter in front that says which. Read as `SignIn` does, so that all spellings of one are
    /// the same. But where `SignIn` refuses the whole query, such as for a repeated name, the codes in it still count.
    static func values(in query: String) -> [[UInt8]] {
        query.utf8.split(separator: UInt8(ascii: "&")).compactMap { pair in
            let parts = pair.split(separator: UInt8(ascii: "="), maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, let name = unescaped(parts[0]), let value = unescaped(parts[1]) else { return nil }
            if name.elementsEqual("code".utf8) { return [UInt8(ascii: "c")] + value }
            return name.elementsEqual("state".utf8) ? [UInt8(ascii: "s")] + value : nil
        }
    }

    private static func unescaped(_ text: some Collection<UInt8>) -> [UInt8]? {
        var bytes: [UInt8] = []
        var rest = text.makeIterator()
        while let byte = rest.next() {
            switch byte {
            case UInt8(ascii: "+"): bytes.append(0x20)
            case UInt8(ascii: "%"):
                guard let high = rest.next().flatMap(digit), let low = rest.next().flatMap(digit) else { return nil }
                bytes.append(high << 4 | low)
            default: bytes.append(byte)
            }
        }
        return bytes
    }

    private static func digit(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: byte - 0x30
        case 0x41...0x46: byte - 0x37
        case 0x61...0x66: byte - 0x57
        default: nil
        }
    }
}
