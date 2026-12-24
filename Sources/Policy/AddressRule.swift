package import MailCore

/// An address or a domain, as the owner writes it in a role.
///
/// Only ASCII letters ignore case, in the part before the `@` too. Everything else is compared byte
/// for byte: `bücher.example` and `xn--bcher-kva.example` are different, so list both if needed.
package struct AddressRule: Sendable, Hashable {
    package enum Kind: Sendable, Hashable {
        case address(EmailAddress)
        /// Every address at exactly this domain.
        case domain([UInt8])
        /// Every address at this domain and at any domain below it.
        case domainAndSubdomains([UInt8])
    }

    package let kind: Kind

    private init(_ kind: Kind) { self.kind = kind }

    /// `text` must be a bare address such as `ann@example.com`.
    package static func address(_ text: String) throws(RoleError) -> AddressRule {
        AddressRule(.address(try parse(text, orThrow: .malformedAddress)))
    }

    /// `text` must be a bare domain such as `example.com`. For subdomains it needs a dot, so that
    /// `com` can't be allowed. Shared endings such as `co.uk` are not recognized.
    package static func domain(_ text: String, includingSubdomains: Bool = false) throws(RoleError) -> AddressRule {
        let domain = try parse("a@" + text, orThrow: .malformedDomain).domain
        guard includingSubdomains else { return AddressRule(.domain(domain)) }
        guard domain.contains(0x2E), domain.first != 0x5B else { throw .domainTooWide }
        return AddressRule(.domainAndSubdomains(domain))
    }

    private static func parse(_ text: String, orThrow error: RoleError) throws(RoleError) -> EmailAddress {
        // Longer than any address, and checked first so that a huge text costs nothing.
        guard text.utf8.count <= 256, let mailbox = try? OutgoingMailbox(address: text) else { throw error }
        return mailbox.address
    }

    /// One address, not a whole domain.
    package var isAddress: Bool {
        if case .address = kind { true } else { false }
    }
}

/// A named group of people, such as "Boat Project".
package struct PeopleGroup: Sendable, Equatable {
    package static let memberLimit = 1000

    /// For showing. Decisions don't use it.
    package let name: String
    /// An empty list is a group of nobody.
    package let members: [AddressRule]

    package init(name: String, members: [AddressRule]) throws(RoleError) {
        _ = try checked(name, as: .group, limit: Role.nameLimit)
        guard members.count <= Self.memberLimit else { throw .tooMany(.groupMembers, limit: Self.memberLimit) }
        self.name = name
        self.members = members
    }
}

/// Finds an address in a set of rules. The time doesn't depend on the number of rules.
struct AddressMatcher: Sendable, Equatable {
    private var addresses: Set<[UInt8]> = []
    private var domains: Set<[UInt8]> = []
    private var parents: Set<[UInt8]> = []
    /// The longest of `parents`, so that a hostile domain with many dots costs little.
    private var longestParent = 0

    init(_ rules: some Sequence<AddressRule>) {
        for rule in rules {
            switch rule.kind {
            case .address(let address): addresses.insert(Self.key(address))
            case .domain(let domain): domains.insert(domain)
            case .domainAndSubdomains(let domain):
                domains.insert(domain)
                parents.insert(domain)
                longestParent = max(longestParent, domain.count)
            }
        }
    }

    /// Exactly these addresses.
    init(addresses: some Sequence<EmailAddress>) {
        self.addresses = Set(addresses.map(Self.key))
    }

    func contains(_ address: EmailAddress) -> Bool {
        if addresses.contains(Self.key(address)) || domains.contains(address.domain) { return true }
        // Only whole labels: what follows each dot.
        let domain = address.domain
        return domain.indices.contains { index in
            domain[index] == 0x2E && domain.count - index - 1 <= longestParent
                && parents.contains(Array(domain[(index + 1)...]))
        }
    }

    /// A domain has no `@`, so two addresses can't give the same key by accident.
    private static func key(_ address: EmailAddress) -> [UInt8] {
        address.localPart.map { (0x41...0x5A).contains($0) ? $0 | 0x20 : $0 } + [0x40] + address.domain
    }
}
