import MailCore
package import Policy

/// What a role allows, in words. It is made from the same `Role` that decides, and a test compares
/// every ability with the decisions.
package struct RoleExplanation: Sendable, Equatable {
    package enum Ability: Sendable, Hashable, CaseIterable {
        case headers, searchText, read, attachments, label, move, trash, draft, send

        /// Follows "Can" or "Can't".
        func words(_ isAllowed: Bool) -> String {
            switch self {
            case .headers:
                isAllowed
                    ? "list and search mail, and see who it is from and to, its subject and its date"
                    : "list or search mail, or see who it is from and to, its subject or its date"
            case .searchText: isAllowed ? "search the text of mail and its attachments" : "search the text of mail"
            case .read: "read the text of mail"
            case .attachments: isAllowed ? "see and open attachments" : "see or open attachments"
            case .label: isAllowed ? "change flags and labels" : "change flags or labels"
            case .move: isAllowed ? "move mail between the folders it can use" : "move mail to another folder"
            case .trash: "move mail to Trash"
            case .draft: "save drafts"
            case .send: "send mail"
            }
        }
    }

    /// Something the owner should know before giving the role to an agent.
    package enum Risk: Sendable, Hashable {
        case sendsWithoutApproval
        case sendsToAnyone(repliesOnly: Bool)
        case sendsToDomain(String)
        /// Many owners share the ending of these domains, such as `co.uk`.
        case sharedEnding(String)
        /// Anybody can get an address there.
        case publicProvider(String)
        case seesAllMail
        case searchesText
        case attachmentsAndSending
        /// Its folders or groups are empty lists.
        case seesNoMail
        case sendsToNobody
        case nowhereToMove
    }

    package let can: [Ability]
    package let cannot: [Ability]
    /// Which mail, and to whom it may send.
    package let limits: [String]
    package let risks: [Risk]

    package init(_ role: Role) {
        let reach = Reach(role)
        can = Ability.allCases.filter(reach.allows)
        cannot = Ability.allCases.filter { !reach.allows($0) }
        limits = Self.mailLimits(role, reach) + (role.sending.map(Self.sendLimits) ?? [])
        risks = Self.risks(role, reach)
    }

    // MARK: Abilities

    /// What the actions and the limits together allow. An action without any mail to use it on, or
    /// anybody to send to, isn't an ability.
    private struct Reach {
        let role: Role
        let hasMail: Bool
        let hasRecipients: Bool

        init(_ role: Role) {
            self.role = role
            let hasFolders = switch role.folders {
            case .any: true
            case .only(let folders): !folders.isEmpty
            }
            let hasPeople = switch role.people {
            case .anyone: true
            case .only(let groups): groups.contains { !$0.members.isEmpty }
            }
            hasMail = hasFolders && hasPeople
            hasRecipients = switch role.sending?.recipients {
            case nil: false
            case .anyone: true
            case .only(let rules): !rules.isEmpty
            }
        }

        func allows(_ ability: Ability) -> Bool {
            switch ability {
            case .headers: has(.headers)
            // A mail server can't search the text alone, so this needs attachments too.
            case .searchText: has(.headers) && SearchField.wholeBody.needs.allSatisfy(has)
            case .read: has(.read)
            case .attachments: has(.attachments)
            case .label: has(.label)
            case .move: has(.move)
            case .trash: has(.trash)
            // A new draft needs no mail.
            case .draft: role.actions.contains(.draft)
            case .send:
                if let sending = role.sending { hasRecipients && (hasMail || !sending.repliesOnly) } else { false }
            }
        }

        private func has(_ action: Action) -> Bool { hasMail && role.actions.contains(action) }
    }

    // MARK: Limits

    private static func mailLimits(_ role: Role, _ reach: Reach) -> [String] {
        guard reach.hasMail else { return ["Sees no mail, so it can't answer any either."] }
        let folders = switch role.folders {
        case .any: "any folder"
        case .only(let names):
            (names.count == 1 ? "the folder " : "the folders ")
                + names.map(\.description).sorted().map(ShownText.quoted).joined(separator: ", ")
        }
        let people = switch role.people {
        case .anyone: "from and to anyone"
        case .only(let groups):
            "with somebody in From, To or Cc who is in "
                + groups.map { ShownText.quoted($0.name) }.joined(separator: " or ")
        }
        let age = switch role.age {
        case .any: "of any age"
        case .atMost(let seconds): "received in the last \(duration(seconds))"
        }
        // A role that only writes uses these limits for the mail that it answers.
        let start = role.actions.isSubset(of: [.draft, .send]) ? "Answers only mail" : "Only mail"
        return ["\(start) in \(folders), \(people), \(age)."]
    }

    private static func duration(_ seconds: Int64) -> String {
        let day: Int64 = 24 * 60 * 60
        guard seconds % day == 0 else { return "\(seconds) seconds" }
        return seconds == day ? "24 hours" : "\(seconds / day) days"
    }

    private static func sendLimits(_ sending: SendLimits) -> [String] {
        let recipients = switch sending.recipients {
        case .anyone: "Any recipient is allowed."
        case .only(let rules) where rules.isEmpty: "Sends to nobody."
        case .only(let rules): "Sends only to " + rules.map(words).joined(separator: ", ") + "."
        }
        return [
            sending.approval == .always
                ? "You approve each message before it is sent."
                : "Messages are sent without asking you.",
            recipients,
            sending.repliesOnly
                ? "Sends only replies to mail that it can see, and only to people in that mail."
                : "Sends new messages and replies.",
            "Counts To, Cc and Bcc together: at most \(sending.recipientsPerMessage) recipient"
                + "\(sending.recipientsPerMessage == 1 ? "" : "s") in a message, "
                + "\(sending.recipientsPerHour) in an hour and \(sending.recipientsPerDay) in a day.",
        ]
    }

    /// An address or a domain.
    static func words(_ rule: AddressRule) -> String {
        switch rule.kind {
        case .address(let address): ShownText.quoted(address.description)
        case .domain(let domain): "every address at \(ShownText.quoted(text(domain)))"
        case .domainAndSubdomains(let domain): "every address at \(ShownText.quoted(text(domain))) and its subdomains"
        }
    }

    private static func text(_ domain: [UInt8]) -> String { String(decoding: domain, as: UTF8.self) }

    // MARK: Risks

    private static func risks(_ role: Role, _ reach: Reach) -> [Risk] {
        var risks: [Risk] = []
        if let sending = role.sending, reach.allows(.send) {
            if sending.approval == .never { risks.append(.sendsWithoutApproval) }
            switch sending.recipients {
            case .anyone: risks.append(.sendsToAnyone(repliesOnly: sending.repliesOnly))
            case .only(let rules):
                for rule in rules {
                    if let domain = rule.domain { risks.append(widerRisk(rule) ?? .sendsToDomain(text(domain))) }
                }
            }
            if reach.allows(.attachments) { risks.append(.attachmentsAndSending) }
        }
        if case .only(let groups) = role.people {
            for rule in groups.flatMap(\.members) {
                // A company's domain is what groups are for, so it is no risk by itself.
                if let risk = widerRisk(rule), !risks.contains(risk) { risks.append(risk) }
            }
        }
        let usesMail = role.actions.contains { $0 != .draft && $0 != .send }
        if usesMail, role.folders == .any, role.people == .anyone, role.age == .any { risks.append(.seesAllMail) }
        if reach.allows(.searchText) { risks.append(.searchesText) }

        if !reach.hasMail, usesMail || role.sending?.repliesOnly == true { risks.append(.seesNoMail) }
        if role.sending != nil, !reach.hasRecipients { risks.append(.sendsToNobody) }
        if reach.allows(.move), case .only(let folders) = role.folders, folders.count == 1 { risks.append(.nowhereToMove) }
        return risks
    }

    private static func widerRisk(_ rule: AddressRule) -> Risk? {
        guard let domain = rule.domain else { return nil }
        let name = text(domain)
        if publicProviders.contains(name) { return .publicProvider(name) }
        guard case .domainAndSubdomains = rule.kind else { return nil }
        return isSharedEnding(name) ? .sharedEnding(name) : nil
    }

    /// The well-known ones. There are many more, so silence doesn't mean that a domain is private.
    private static let publicProviders: Set<String> = [
        "gmail.com", "googlemail.com", "outlook.com", "hotmail.com", "live.com", "msn.com", "yahoo.com", "ymail.com",
        "aol.com", "icloud.com", "me.com", "mac.com", "proton.me", "protonmail.com", "pm.me", "fastmail.com", "gmx.com",
        "gmx.net", "gmx.de", "web.de", "t-online.de", "mail.com", "mail.ru", "yandex.com", "yandex.ru", "qq.com",
        "163.com", "126.com", "zoho.com", "tutanota.com", "tuta.com", "hey.com", "orange.fr", "free.fr", "libero.it",
    ]

    /// Guessed from the shape: a country's two letters after one of the usual words, such as `co.uk`.
    /// The full list is long and changes often.
    private static func isSharedEnding(_ name: String) -> Bool {
        let parts = name.split(separator: ".")
        let words: Set<Substring> = [
            "ac", "co", "com", "edu", "gen", "go", "gob", "gov", "govt", "gv", "ltd", "me", "mil", "ne", "net", "nom",
            "or", "org", "plc", "sch",
        ]
        return parts.count == 2 && parts[1].count == 2 && words.contains(parts[0])
    }
}

extension RoleExplanation.Risk {
    package var words: String {
        switch self {
        case .sendsWithoutApproval: "It sends mail without asking you. A message can't be called back."
        case .sendsToAnyone(repliesOnly: false): "It can send to any address."
        case .sendsToAnyone(repliesOnly: true):
            "It can send to any address in mail that it can see, and whoever writes a mail chooses those."
        case .sendsToDomain(let domain): "It can send to anybody who has an address at \(ShownText.quoted(domain))."
        case .sharedEnding(let domain):
            "\(ShownText.quoted(domain)) is an ending that many owners share, so its subdomains belong to strangers."
        case .publicProvider(let domain):
            "Anybody can get an address at \(ShownText.quoted(domain)), so this allows strangers."
        case .seesAllMail: "It can use all mail in the account: every folder, anyone, any age."
        case .searchesText: "It can search the text of mail and its attachments, which quickly finds passwords, codes and private matters."
        case .attachmentsAndSending: "It can open attachments and send mail, so it can pass on what is in them."
        case .seesNoMail: "It can't see any mail, because its folders or its people are empty."
        case .sendsToNobody: "It can't send, because its list of recipients is empty."
        case .nowhereToMove: "It has only one folder, so there is nowhere to move mail to."
        }
    }
}

extension AddressRule {
    /// `nil` for a single address.
    fileprivate var domain: [UInt8]? {
        switch kind {
        case .address: nil
        case .domain(let domain), .domainAndSubdomains(let domain): domain
        }
    }
}
