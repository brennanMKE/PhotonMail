/// SMTP submission. ``MessageDelivery`` is the only way in, and it takes only an `ApprovedMessage`, which
/// only `Outbox` can make.
package enum SMTPModule {
    /// The module's name, as in docs/PLAN.md section 3.
    package static let name = "SMTP"
}
