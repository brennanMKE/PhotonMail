import HTTPCore
package import MailTransport

/// Where the passwords of the accounts come from. **Nothing implements it yet** except tests: where PhotonMail keeps
/// passwords is the owner's decision (#0010, #0030).
///
/// Never put a password in an error, a log or a description. The error can't hold one.
package protocol PasswordSource: Sendable {
    /// The password for the account's IMAP and SMTP server. PhotonMail logs in with `account.user`.
    ///
    /// It is asked again for each connection, by several tasks at the same time, and the answer isn't kept. So a
    /// changed password counts from the next connection on. It must not block its thread, and must end soon when it is
    /// cancelled, which happens after ``PasswordRequest/limit``.
    func password(for account: MailConfiguration.Account) async throws(PasswordProblem) -> String
}

/// Asks a ``PasswordSource``, and gives up after a while.
enum PasswordRequest {
    /// Less than a connection may take to open, so that the owner hears that the password was missing.
    static let limit = Duration.seconds(20)

    static func credentials<C: Clock>(
        for account: MailConfiguration.Account, from source: any PasswordSource, clock: C
    ) async throws -> Credentials where C.Duration == Duration {
        let password = try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask { try await source.password(for: account) }
            group.addTask {
                try await clock.sleep(until: clock.now.advanced(by: limit), tolerance: nil)
                throw PasswordProblem.timedOut
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw PasswordProblem.unavailable }
            return first
        }
        do { return try Credentials(user: account.user, password: password) } catch { throw PasswordProblem.unusable }
    }
}
