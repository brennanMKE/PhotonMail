/// One agent. Results and limits belong to it, whichever of its tokens it uses.
package struct AgentID: Hashable, Sendable {
    package let name: String
    package init(_ name: String) { self.name = name }
}

/// The agent behind a request whose token was accepted.
package struct Agent: Hashable, Sendable {
    package let id: AgentID
    /// Which token it was, never the token itself, so the second check can tell a revoked token
    /// from its replacement.
    package let tokenID: String

    package init(id: AgentID, tokenID: String) {
        self.id = id
        self.tokenID = tokenID
    }
}
