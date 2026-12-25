import HTTPCore
import MailCore
import OpenIDConnect

/// What a person can do only with a fresh sign-in. It travels as text in the signed cookie of that sign-in, and the
/// provider's token is bound to it, so a sign-in for one action fits no other.
enum OwnerAction: Sendable, Equatable {
    /// Approve this message of the outbox, with exactly these bytes and recipients.
    case approve(message: String, digest: SIMD8<UInt32>)
    /// Turn sending on again. The mark is that of the stop that the owner saw.
    case continueSending(mark: String)
}

/// Proof that a person signed in at their identity provider for one ``OwnerAction``, after they asked for it. This is the only thing
/// that can approve a message.
///
/// **Only this file makes one,** from what `SignIn` of PhotonHTTP hands over, and only this file touches that type. A session isn't
/// enough, and neither is a token of an agent. `scripts/check_rules.py` makes sure of it.
///
/// It isn't enough by itself: ``OwnerDecisions`` checks the time, whose message it is, and that it is used once.
struct FreshSignIn: Sendable {
    /// Random, and different for each time somebody asked.
    let id: String
    let action: OwnerAction
    let person: PersonID
    /// Of the question in ``PeopleDirectory`` that it answers.
    let mark: String
    /// Seconds since 1970, by PhotonMail's clock.
    let askedAt: Int64
    /// When the person signed in, by the provider's clock.
    let signedInAt: Int64
    /// When they came back, by PhotonMail's clock.
    private(set) var arrivedAt: Int64 = .min

    private init?(_ approval: Approval) {
        let parts = approval.action.split(separator: " ", omittingEmptySubsequences: false)
        guard let time = parts.last.flatMap({ Int64($0) }) else { return nil }
        switch parts.first {
        case "approve" where parts.count == 5:
            guard let digest = SHA256.words(hex: parts[2].utf8) else { return nil }
            action = .approve(message: String(parts[1]), digest: digest)
        case "continue" where parts.count == 4:
            action = .continueSending(mark: String(parts[1]))
        default: return nil
        }
        mark = String(parts[parts.count - 2])
        (id, person, askedAt, signedInAt) = (approval.id, PersonID(approval.identity), time, approval.authenticatedAt)
    }

    /// Sends the person to the provider. Show them what they agree to first.
    ///
    /// Open the question with ``OwnerDecisions/ask(for:by:at:)`` before, which gives the mark.
    /// The answer has the address of the provider in `Location`, or is a page that says what went wrong.
    static func ask(
        for action: OwnerAction, mark question: String, at time: Int64, with signIn: SignIn, in session: Session, returnTo path: String
    ) async -> HTTPResponse {
        let text = switch action {
        case .approve(let message, let digest): "approve \(message) \(SHA256.hex(digest)) \(question) \(time)"
        case .continueSending(let mark): "continue \(mark) \(question) \(time)"
        }
        return await signIn.requestApproval(of: text, in: session, returnTo: path)
    }

    /// What `SignIn` calls when somebody comes back from the provider.
    static func receiver(
        at now: @escaping @Sendable () -> Int64, _ use: @escaping @Sendable (FreshSignIn) -> HTTPResponse
    ) -> @Sendable (Approval) async throws -> HTTPResponse {
        { approval in
            guard var fresh = FreshSignIn(approval) else { return PeoplePages.problem(.badRequest, "Nothing was approved. Please start again.") }
            fresh.arrivedAt = now()
            return use(fresh)
        }
    }
}
