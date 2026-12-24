package import HTTPCore
import Synchronization

/// The tokens that are accepted. An agent may have several, so that one can be replaced: add the
/// new one, give it to the agent, then revoke the old one.
///
/// Every request for PhotonMail's paths reads it. The lock is held only to copy a reference or to
/// change the list, never while hashing, comparing or waiting.
package final class TokenRegistry: Sendable {
    package enum Problem: Error, Hashable, Sendable {
        /// A token with this ID exists or was revoked. IDs aren't used twice, because commands and
        /// streams of the old token are known only by its ID.
        case idInUse(String)
        /// The token with this ID has the hash of another one.
        case sameToken(String)
        /// Exactly this token was revoked. Only a restart can make it valid again.
        case revoked(String)
        case tooManyTokens
    }

    /// Revoked tokens count too, until a restart.
    package static let capacity = 1024

    /// What ``replace(with:beforeNew:)`` did, as the IDs of tokens.
    package struct Change: Sendable, Equatable {
        package let added: [String]
        package let revoked: [String]
    }

    private struct Entry {
        enum State { case new, valid, revoked }

        let token: StoredToken
        var state = State.valid
        var isValid: Bool { state == .valid }
    }

    private let entries = Mutex<[Entry]>([])

    /// Accepts no token until one is added.
    package init() {}

    package func add(_ token: StoredToken) throws(Problem) {
        let problem: Problem? = entries.withLock { entries in
            let id = token.agent.tokenID
            guard entries.count < Self.capacity else { return .tooManyTokens }
            if entries.contains(where: { $0.token.agent.tokenID == id }) { return .idInUse(id) }
            if entries.contains(where: { $0.token.hash == token.hash }) { return .sameToken(id) }
            entries.append(Entry(token: token))
            return nil
        }
        if let problem { throw problem }
    }

    /// Refuses the token from now on. Returns `false` if it isn't a valid token's ID.
    ///
    /// This alone doesn't end the agent's open streams. `MailService.revoke` does both.
    package func revoke(_ tokenID: String) -> Bool {
        entries.withLock { entries in
            guard let index = entries.firstIndex(where: { $0.token.agent.tokenID == tokenID && $0.state != .revoked }) else {
                return false
            }
            entries[index].state = .revoked
            return true
        }
    }

    /// Makes `tokens` the only valid ones, or throws and changes nothing. A token that isn't there any
    /// more is revoked, with all that this means: it can't come back.
    ///
    /// Tokens that stay are never refused in between. `MailService.replaceTokens` also ends open streams.
    ///
    /// - Parameter step: called without the lock, when the old tokens are refused already and the new ones
    ///   aren't accepted yet. So nobody has a revoked token and what `step` allows, or a new token
    ///   and what it takes away.
    package func replace(with tokens: [StoredToken], beforeNew step: () -> Void = {}) throws(Problem) -> Change {
        let result: Result<Change, Problem> = entries.withLock { entries in
            var positions: [String: Int] = [:]
            for (index, entry) in entries.enumerated() { positions[entry.token.agent.tokenID] = index }
            var hashes = Set(entries.map(\.token.hash))
            var kept: Set<Int> = []
            var added: [Entry] = []
            for token in tokens {
                let id = token.agent.tokenID
                if let index = positions[id] {
                    guard index < entries.count, entries[index].token == token else { return .failure(.idInUse(id)) }
                    guard entries[index].state != .revoked else { return .failure(.revoked(id)) }
                    guard kept.insert(index).inserted else { return .failure(.idInUse(id)) }
                } else {
                    guard hashes.insert(token.hash).inserted else { return .failure(.sameToken(id)) }
                    positions[id] = entries.count + added.count
                    added.append(Entry(token: token, state: .new))
                }
            }
            guard entries.count + added.count <= Self.capacity else { return .failure(.tooManyTokens) }

            // Nothing can go wrong from here on. The new ones have their places already.
            var revoked: [String] = []
            for index in entries.indices where entries[index].state != .revoked && !kept.contains(index) {
                entries[index].state = .revoked
                revoked.append(entries[index].token.agent.tokenID)
            }
            entries += added
            return .success(Change(added: added.map(\.token.agent.tokenID), revoked: revoked))
        }
        let change = try result.get()
        step()
        entries.withLock { entries in
            for index in entries.indices where entries[index].state == .new { entries[index].state = .valid }
        }
        return change
    }

    /// Revokes every token that isn't one of `tokens`, and accepts no new one. So it can only take access away.
    /// Returns the IDs of the revoked ones.
    ///
    /// It is for a list that ``replace(with:beforeNew:)`` can't take. A token that is there for the same
    /// agent with another ID stays valid under its old one: nobody took it away.
    ///
    /// This alone doesn't end open streams. `MailService.revokeTokens` does both.
    package func revokeAll(except tokens: [StoredToken]) -> [String] {
        var agents: [TokenHash: AgentID] = [:]
        for token in tokens { agents[token.hash] = token.agent.id }
        return entries.withLock { entries in
            var revoked: [String] = []
            for index in entries.indices where entries[index].state != .revoked {
                let token = entries[index].token
                if agents[token.hash] == token.agent.id { continue }
                entries[index].state = .revoked
                revoked.append(token.agent.tokenID)
            }
            return revoked
        }
    }

    /// No token is valid, so nobody gets in.
    package var isClosed: Bool { !entries.withLock { $0 }.contains(where: \.isValid) }

    /// Whether the token that `agent` came with is still valid.
    package func isValid(_ agent: Agent) -> Bool {
        entries.withLock { $0 }.contains { $0.token.agent == agent && $0.isValid }
    }

    /// The agent that sent `request`, or `nil` without exactly one `Authorization` header that has a
    /// valid token. The rest of the request, such as its URL, is never searched for one.
    package func agent(for request: HTTPRequest) -> Agent? {
        var values = request.headers.values(for: .authorization).makeIterator()
        guard let value = values.next(), values.next() == nil,
            let token = request.withSpan(of: value, { AgentToken(authorization: $0) })
        else { return nil }
        return agent(for: token)
    }

    /// Compares with every entry, whole, and without stopping at a match. So the time depends on
    /// the number of tokens, not on the one that was sent.
    ///
    /// The compiler doesn't promise that, but the hash makes a leak harmless: the time could only
    /// tell something about the hash of a guess, which doesn't help to find a token.
    func agent(for token: AgentToken) -> Agent? {
        let hash = token.hash.words
        let entries = entries.withLock { $0 }
        var match = 0  // The entry's position plus one.
        for index in entries.indices {
            let words = entries[index].token.hash.words ^ hash
            let difference = words.indices.reduce(0) { $0 | words[$1] }
            match |= (difference == 0 ? 1 : 0) * (index + 1)
        }
        guard match > 0, entries[match - 1].isValid else { return nil }
        return entries[match - 1].token.agent
    }
}
