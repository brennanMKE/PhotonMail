/// The secret that operation IDs are made with, so that a repeated key gives the same ID after a restart.
///
/// It is made with the ledger and is a part of its file. So it is as private as that, and there is never a
/// ledger with another secret than the one its messages were submitted under.
///
/// Only ``reveal()`` gives it. Printing or dumping it shows that there is one, not what it is.
package struct LedgerSecret: Sendable, Hashable {
    private let words: SIMD8<UInt32>

    init(_ words: SIMD8<UInt32>) { self.words = words }

    /// 256 bits from the system's secure generator.
    static func random() -> LedgerSecret {
        var system = SystemRandomNumberGenerator()
        return LedgerSecret(.random(in: 0 ... .max, using: &system))
    }

    /// Never log it or put it in an error.
    package func reveal() -> SIMD8<UInt32> { words }
}

extension LedgerSecret: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    package var description: String { "LedgerSecret(hidden)" }
    package var debugDescription: String { description }
    package var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// The command that a message came with. The ledger keeps it with the permit, so that the same command never
/// sends a second message, even if that would have other bytes, such as another date.
package struct SubmittedOperation: Sendable, Hashable {
    /// The operation's ID: the same for the same agent, account and key, and random without a key.
    package let id: SIMD8<UInt32>
    /// Tells whether the same key came with the same message. Make it with the ledger's secret: a plain hash
    /// of a short text can be guessed.
    package let content: SIMD8<UInt32>
    /// Seconds since 1970, for showing only.
    package let submitted: Int64

    package init(id: SIMD8<UInt32>, content: SIMD8<UInt32>, submitted: Int64) {
        self.id = id
        self.content = content
        self.submitted = submitted
    }
}

/// What a new run of the program has to know of the ones before it.
package struct LedgerMemory: Sendable {
    /// A message that was sent, or may have been.
    package struct Send: Sendable, Hashable {
        package let operation: SubmittedOperation
        package let agent: String
        package let account: String
        /// If it is `false`, nobody knows whether it was sent.
        package let isCertain: Bool
    }

    package let secret: LedgerSecret
    /// Oldest first. Never more than the ledger remembers, which the ceiling limits.
    package let sends: [Send]
}
