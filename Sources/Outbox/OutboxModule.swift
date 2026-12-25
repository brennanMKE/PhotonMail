/// The outbox: approvals, send limits and the send ledger. docs/OUTBOX.md describes it.
///
/// - Only this module can make an ``ApprovedMessage``, and `SMTP` sends nothing else.
/// - Only the owner may approve. ``OwnerProof`` says who may make one. Only one place in `PhotonMail`
///   does, after a fresh sign-in. The same goes for calling ``SendLedger/resume()``.
package enum OutboxModule {
    /// The module's name, as in docs/PLAN.md section 3.
    package static let name = "Outbox"
}
