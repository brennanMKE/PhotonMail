import AgentInterface

/// What `photonmail token` prints.
package enum NewToken {
    /// A new token and its entry for the configuration. **It has the token itself:** show it once, and never
    /// log or store it.
    package static func text() -> String { text(for: .random()) }

    static func text(for token: AgentToken) -> String {
        let hash = token.hash.description
        return """
            The new token, for its agent only. PhotonMail doesn't keep it and can't show it again:

              \(token.reveal())

            Its entry for "tokens" of that agent in the configuration:

              {"id": "token-\(hash.prefix(8))", "sha256": "\(hash)"}

            The ID is your name for the token. You can choose another that was never used.

            """
    }
}
