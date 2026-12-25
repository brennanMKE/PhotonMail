import MailTestSupport
import HTTPCore
import Synchronization
import Testing
@testable import AgentInterface

private func token(_ text: String) -> AgentToken? {
    ByteBuffer(bytes: text.utf8).withReadableSpan { AgentToken($0) }
}

/// A request with these `Authorization` headers.
private func request(_ values: [String]) -> HTTPRequest {
    let storage = HTTPRequestStorage()
    func append(_ text: String) -> ByteView {
        let start = storage.buffer.writerIndex
        storage.buffer.append(contentsOf: Array(text.utf8))
        return ByteView(offset: start, length: text.utf8.count)
    }
    let path = append("/")
    for value in values { storage.fields.append(.authorization, nameView: append("authorization"), valueView: append(value)) }
    return HTTPRequest(method: .get, path: path, headers: storage.fieldsView)
}

private func agent(_ name: String, _ tokenID: String) -> Agent { Agent(id: AgentID(name), tokenID: tokenID) }

extension TokenRegistry {
    /// Adds a new token and returns it.
    fileprivate func issue(to agent: Agent) throws -> AgentToken {
        let token = AgentToken.random()
        try add(StoredToken(agent: agent, hash: token.hash))
        return token
    }
}

@Suite struct AgentTokenTests {
    @Test func tokensAreRandomAndReadBack() throws {
        let texts = (0..<1000).map { _ in AgentToken.random().reveal() }
        #expect(Set(texts).count == texts.count)
        for text in texts {
            #expect(text.hasPrefix("pmail_") && text.utf8.count == 70)
            #expect(token(text)?.reveal() == text)
        }
        // Every bit of the 64 digits is sometimes set and sometimes not.
        for position in 6..<70 {
            let digits = try texts.map { try #require(UInt8(String(Array($0)[position]), radix: 16)) }
            #expect(digits.reduce(0, |) == 15 && digits.reduce(15, &) == 0)
        }
    }

    @Test func malformedTokensAreRefused() {
        let text = AgentToken.random().reveal()
        let digits = text.dropFirst(6)
        for bad in [
            "", "pmail_", String(digits), String(text.dropLast()), text + "0", " " + text.dropLast(), "Pmail_\(digits)", "xmail_\(digits)",
            "pmail_\(digits.dropLast())g", "pmail_\(digits.dropLast())A", "pmail_\(digits.dropLast())\0", "pmail_\(digits.dropLast(2))é",
        ] {
            #expect(token(bad) == nil)
        }
    }

    /// Made with `printf %s <token> | shasum -a 256`.
    @Test func hashIsTheSHA256OfTheText() throws {
        let known = try #require(token("pmail_" + String(repeating: "0123456789abcdef", count: 4)))
        #expect(known.hash.description == "b0405b7a500d53efb05cdfb14f10b946789966d070b0876da3f0909e463440ff")
        #expect(TokenHash(known.hash.description) == known.hash)
        #expect(TokenHash("") == nil && TokenHash(known.hash.description.uppercased()) == nil)
    }

    @Test func nothingShowsATokenByAccident() throws {
        struct Holder { let token: AgentToken, list: [AgentToken] }
        let token = AgentToken.random()
        let holder = Holder(token: token, list: [token])
        var dumped = ""
        dump(holder, to: &dumped)
        dump(token, to: &dumped)
        let stored = StoredToken(agent: agent("a", "1"), hash: token.hash)
        let registry = TokenRegistry()
        try registry.add(stored)
        var texts = [
            "\(token)", String(describing: token), String(reflecting: token), "\(holder)", String(reflecting: holder), dumped,
            "\(stored)", String(reflecting: stored), "\(registry)", "\(Optional(token) as Any)",
        ]
        for id in ["1", "2"] {
            let problem = #expect(throws: TokenRegistry.Problem.self) {
                try registry.add(StoredToken(agent: agent("b", id), hash: token.hash))
            }
            texts.append(String(reflecting: problem))
        }
        let secret = token.reveal().dropFirst(6)
        // The bytes as numbers would be as bad.
        let bytes = secret.utf8.prefix(8).map(String.init).joined(separator: ", ")
        for text in texts {
            #expect(!text.contains(secret.prefix(8)) && !text.contains("pmail_") && !text.contains(bytes))
        }
        #expect(Mirror(reflecting: token).children.isEmpty)
    }
}

@Suite(.timeLimit(.minutes(1))) struct TokenRegistryTests {
    @Test func onlyOneBearerHeaderIsAccepted() throws {
        let registry = TokenRegistry()
        let alice = agent("alice", "a1")
        let text = try registry.issue(to: alice).reveal()
        for good in ["Bearer \(text)", "bearer \(text)", "BEARER   \(text)"] {
            #expect(registry.agent(for: request([good])) == alice)
        }
        for bad in [
            [], [""], ["Bearer"], ["Bearer "], [text], ["Bearer\(text)"], ["Bearer\t\(text)"], ["Basic \(text)"], ["Bearer \(text) "],
            ["Bearer \(text),"], ["Bearer Bearer \(text)"], ["Bearer \(text)", "Bearer \(text)"], ["", "Bearer \(text)"],
            ["Bearer \(text)", ""], ["Bearer \(AgentToken.random().reveal())"],
        ] {
            #expect(registry.agent(for: request(bad)) == nil)
        }
        #expect(TokenRegistry().agent(for: request(["Bearer \(text)"])) == nil)
    }

    @Test func aReplacedTokenStopsAndTheOthersWork() throws {
        let registry = TokenRegistry()
        let (old, new, bob) = (agent("alice", "a1"), agent("alice", "a2"), agent("bob", "b1"))
        let oldToken = try registry.issue(to: old)
        let bobToken = try registry.issue(to: bob)
        let newToken = try registry.issue(to: new)
        #expect(registry.agent(for: oldToken) == old && registry.agent(for: newToken) == new)
        #expect(!registry.revoke("none"))
        #expect(registry.revoke("a1"))
        #expect(!registry.revoke("a1"))
        #expect(registry.agent(for: oldToken) == nil && !registry.isValid(old))
        #expect(registry.agent(for: newToken) == new && registry.isValid(new))
        #expect(registry.agent(for: bobToken) == bob && registry.isValid(bob))
        // The ID belongs to bob.
        #expect(!registry.isValid(agent("alice", "b1")))
    }

    /// Otherwise what the old token left waiting would be accepted again.
    @Test func neitherAnIDNorATokenIsUsedTwice() throws {
        let registry = TokenRegistry()
        let token = try registry.issue(to: agent("alice", "a1"))
        for _ in 0..<2 {
            #expect(throws: TokenRegistry.Problem.idInUse("a1")) { try registry.issue(to: agent("bob", "a1")) }
            #expect(throws: TokenRegistry.Problem.sameToken("b1")) {
                try registry.add(StoredToken(agent: agent("bob", "b1"), hash: token.hash))
            }
            _ = registry.revoke("a1")
        }
        #expect(registry.agent(for: token) == nil)
    }

    @Test func replacingAllTokensRevokesTheMissingOnes() throws {
        let registry = TokenRegistry()
        let agents = [agent("alice", "a1"), agent("alice", "a2"), agent("bob", "b1"), agent("carol", "c1")]
        let tokens = agents.map { _ in AgentToken.random() }
        let stored = zip(agents, tokens).map { StoredToken(agent: $0, hash: $1.hash) }
        func accepted() -> [Bool] {
            zip(agents, tokens).map { agent, token in
                let isFound = registry.agent(for: token) == agent
                #expect(registry.isValid(agent) == isFound)
                return isFound
            }
        }
        #expect(try registry.replace(with: Array(stored[..<3])) == .init(added: ["a1", "a2", "b1"], revoked: []))
        #expect(accepted() == [true, true, true, false])
        #expect(try registry.replace(with: [stored[2], stored[0], stored[1]]) == .init(added: [], revoked: []))

        // In between, the old ones are refused, the new one isn't accepted yet, and the others work.
        var between: [Bool] = []
        #expect(try registry.replace(with: Array(stored[1...])) { between = accepted() } == .init(added: ["c1"], revoked: ["a1"]))
        #expect(between == [false, true, true, false] && accepted() == [false, true, true, true])

        // Each of these changes nothing, also what would be right in it.
        let new = StoredToken(agent: agent("dave", "d1"), hash: AgentToken.random().hash)
        for (wrong, problem) in [
            (stored[0], .revoked("a1")),
            (StoredToken(agent: agents[0], hash: new.hash), .idInUse("a1")),
            (StoredToken(agent: agents[3], hash: new.hash), .idInUse("c1")),
            (StoredToken(agent: agent("bob", "c1"), hash: stored[3].hash), .idInUse("c1")),
            (StoredToken(agent: agent("alice", "a3"), hash: stored[0].hash), .sameToken("a3")),
            (StoredToken(agent: agent("carol", "c2"), hash: stored[3].hash), .sameToken("c2")),
            (new, .idInUse("d1")), (stored[1], .idInUse("a2")),
            (StoredToken(agent: agent("dave", "d2"), hash: new.hash), .sameToken("d2")),
        ] as [(StoredToken, TokenRegistry.Problem)] {
            var isCalled = false
            #expect(throws: problem) { try registry.replace(with: [new, stored[1], wrong]) { isCalled = true } }
            #expect(!isCalled && accepted() == [false, true, true, true])
        }
        #expect(!registry.isValid(new.agent))

        #expect(try registry.replace(with: []) == .init(added: [], revoked: ["a2", "b1", "c1"]))
        #expect(accepted() == [false, false, false, false])
    }

    /// Only takes access away, whatever is in the list.
    @Test func revokingAllButTheListedTokens() throws {
        let registry = TokenRegistry()
        let agents = (1...6).map { agent("agent \($0)", "\($0)") }
        let tokens = agents.map { _ in AgentToken.random() }
        let stored = zip(agents, tokens).map { StoredToken(agent: $0, hash: $1.hash) }
        _ = try registry.replace(with: stored)
        #expect(registry.revoke("6"))
        let (new, changed) = (AgentToken.random(), AgentToken.random())
        let list = [
            stored[0], StoredToken(agent: agent("new", "n"), hash: new.hash),
            // Another token with the ID, the token for another agent, and the token with another ID.
            StoredToken(agent: agents[1], hash: changed.hash), StoredToken(agent: agent("other", "3"), hash: tokens[2].hash),
            StoredToken(agent: agent("agent 4", "x"), hash: tokens[3].hash), stored[5],
        ]
        #expect(registry.revokeAll(except: list) == ["2", "3", "5"])
        #expect(registry.revokeAll(except: list) == [])
        #expect(tokens.map { registry.agent(for: $0) } == [agents[0], nil, nil, agents[3], nil, nil])
        for token in [new, changed] { #expect(registry.agent(for: token) == nil) }
        #expect(!registry.isClosed)

        // They can't come back, and the new one is still unknown, so it can.
        #expect(throws: TokenRegistry.Problem.revoked("5")) { try registry.replace(with: [stored[0], stored[4]]) }
        #expect(try registry.replace(with: [stored[0], stored[3], list[1]]) == .init(added: ["n"], revoked: []))
        #expect(registry.agent(for: new) == agent("new", "n"))
        #expect(registry.revokeAll(except: []) == ["1", "4", "n"] && registry.isClosed)
    }

    /// Revoked tokens keep their places, or their IDs could be used again.
    @Test func replacingHoldsToTheLimit() throws {
        let registry = TokenRegistry()
        func tokens(_ numbers: Range<Int>) -> [StoredToken] {
            numbers.map { StoredToken(agent: agent("agent", "\($0)"), hash: AgentToken.random().hash) }
        }
        let first = tokens(0..<TokenRegistry.capacity - 1)
        _ = try registry.replace(with: first)
        #expect(throws: TokenRegistry.Problem.tooManyTokens) { try registry.replace(with: tokens(5000..<5002)) }
        #expect(registry.isValid(first[0].agent))
        #expect(try registry.replace(with: tokens(5000..<5001)).revoked.count == first.count)
        #expect(throws: TokenRegistry.Problem.tooManyTokens) { try registry.replace(with: tokens(6000..<6001)) }
    }

    @Test func findsEachOfManyTokensUpToTheLimit() throws {
        let registry = TokenRegistry()
        let agents = (0..<TokenRegistry.capacity).map { agent("agent \($0 % 100)", "\($0)") }
        let tokens = try agents.map { try registry.issue(to: $0) }
        #expect(throws: TokenRegistry.Problem.tooManyTokens) { try registry.issue(to: agent("one more", "x")) }
        for n in stride(from: 0, to: agents.count, by: 3) { #expect(registry.revoke("\(n)")) }
        for n in Array(0..<10) + Array(stride(from: 10, to: agents.count - 10, by: 7)) + Array(agents.count - 10..<agents.count) {
            #expect(registry.agent(for: tokens[n]) == (n % 3 == 0 ? nil : agents[n]))
        }
        #expect(registry.agent(for: .random()) == nil)
    }

    /// Once `revoke` has returned, nobody gets in with the token.
    @Test func revokingWhileOthersLookTokensUp() async throws {
        let registry = TokenRegistry()
        let agents = (0..<50).map { agent("agent", "\($0)") }
        let tokens = try agents.map { try registry.issue(to: $0) }
        let keptAgent = agent("kept", "kept")
        let kept = try registry.issue(to: keptAgent)
        let revoked = Atomic<Int>(0)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    while true {
                        let count = revoked.load(ordering: .acquiring)
                        for n in 0..<count where registry.agent(for: tokens[n]) != nil || registry.isValid(agents[n]) {
                            Issue.record("a revoked token was accepted")
                        }
                        if registry.agent(for: kept) != keptAgent { Issue.record("another token was refused") }
                        if count == agents.count { return }
                        try await pause()
                    }
                }
            }
            for n in agents.indices {
                #expect(registry.revoke("\(n)"))
                revoked.store(n + 1, ordering: .releasing)
                try await pause()
            }
            try await group.waitForAll()
        }
    }
}
