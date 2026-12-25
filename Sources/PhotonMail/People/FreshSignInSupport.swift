/// Whether a provider can prove that somebody has just signed in again, as far as its issuer tells. Approving a
/// message needs that (#0055).
///
/// It is only for explaining a configuration. What decides is the token at each approval: without a time in it that is
/// recent enough, nothing is approved, whatever is said here.
enum FreshSignInSupport: Equatable {
    /// Nothing is known about it here. That is normal for a provider of your own.
    case unknown
    /// Its documentation doesn't promise it.
    case doubtful
    /// It doesn't say when somebody signed in.
    case missing

    /// From the providers' published settings and documentation, December 2026. See PhotonHTTP's guide to identity
    /// providers.
    init(issuer: String) {
        self = switch issuer {
        case "https://appleid.apple.com": .missing
        case "https://accounts.google.com": .doubtful
        default: .unknown
        }
    }

    /// For the owner, about the provider that was just named.
    var words: String {
        switch self {
        case .unknown:
            "This check can't tell whether it proves a fresh sign-in, which approving a message needs: it must send \"auth_time\". "
                + "If it doesn't, people can sign in, but every approval is refused."
        case .doubtful:
            "It probably can't be used to approve messages: its documentation doesn't promise to ask again and to say when somebody signed in. "
                + "If it doesn't, people can sign in, but every approval is refused."
        case .missing:
            "It can't be used to approve messages, because it doesn't say when somebody signed in. People can sign in and look."
        }
    }
}
