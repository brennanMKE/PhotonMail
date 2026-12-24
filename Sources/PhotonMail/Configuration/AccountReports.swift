import MailTransport
import Synchronization

/// Tells the owner once when an account's server can't be used, and once when it works again.
///
/// An account may fail again and again, so the same reason isn't repeated. Nothing in a report comes from a
/// server or from mail.
final class AccountReports: Sendable {
    enum Service: String, Sendable { case imap = "IMAP", watching = "IMAP (for new mail)", smtp = "SMTP" }

    private struct Key: Hashable {
        let account: String
        let service: Service
    }

    /// At most three for each account.
    private let problems = Mutex<[Key: ConnectionProblem]>([:])
    private let report: @Sendable (String) -> Void

    init(_ report: @escaping @Sendable (String) -> Void) { self.report = report }

    /// - Parameter problem: `nil` if the server works.
    func note(_ problem: ConnectionProblem?, of service: Service, for account: MailConfiguration.Account) {
        let key = Key(account: account.name.description, service: service)
        let old = problems.withLock { problems in
            defer { problems[key] = problem }
            return problems[key]
        }
        guard old != problem else { return }
        let server = service == .smtp ? account.smtp : account.imap
        let place = "account \(ShownText.shortened(key.account)), \(service.rawValue) server \(server.name), port \(server.port)"
        // Not under the lock.
        report(problem.map { "\(place): \($0). It is tried again later. Other accounts aren't affected" } ?? "\(place): it works again")
    }
}
