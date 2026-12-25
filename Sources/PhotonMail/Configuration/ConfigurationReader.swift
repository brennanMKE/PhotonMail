import AgentInterface
import MailCore
import OpenIDConnect
import Outbox
import Policy

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Turns the bytes of the file into a checked configuration.
///
/// It goes on after a mistake, to report several at once, but then gives no configuration. Every
/// function that returns `nil` has reported why.
struct ConfigurationReader {
    private struct Finding {
        let severity: ConfigurationProblem.Severity
        let offset: Int
        let path: [JSONStep]
        let message: String
    }

    /// A value and where it is.
    private struct Node {
        let value: JSONValue
        let path: [JSONStep]
        /// Where its key starts, or the value itself if it has none.
        let start: Int
    }

    /// A value under a name that the owner chose.
    private struct Named<Value> {
        let name: String
        let node: Node
        /// `nil` if something in it is wrong.
        let value: Value?
    }

    /// The values with names of one kind, such as the groups.
    private struct Table<Value> {
        var entries: [Named<Value>] = []
        /// Bytes, because `String` calls two spellings of `é` equal.
        var positions: [[UInt8]: Int] = [:]
        var used: Set<Int> = []
        /// The whole list couldn't be read, so nothing can be said about what isn't in it.
        var isUnreadable = false

        var values: [Value] { entries.compactMap(\.value) }
    }

    /// A key that an object may have.
    private struct Key {
        let name: String
        /// What to do if it is missing. `nil` if it may be missing.
        let need: String?

        init(_ name: String, _ need: String? = "") { (self.name, self.need) = (name, need) }
    }

    private let isServing: Bool
    private var findings: [Finding] = []
    private var hasErrors = false
    /// Of all agents, because a token names one agent, and an ID one token. `TokenRegistry` compares
    /// IDs as `String` too.
    private var tokenIDs: Set<String> = []
    private var tokenHashes: Set<TokenHash> = []
    private var validTokenCount = 0

    /// - Parameter isServing: see ``MailConfiguration/check(_:isServing:)``.
    init(isServing: Bool) { self.isServing = isServing }

    // MARK: Reporting

    private mutating func error(_ message: String, at node: Node) {
        report(.error, message, offset: node.value.offset, path: node.path)
    }

    private mutating func warn(_ message: String, at node: Node) {
        report(.warning, message, offset: node.start, path: node.path)
    }

    private mutating func report(
        _ severity: ConfigurationProblem.Severity, _ message: String, offset: Int, path: [JSONStep]
    ) {
        if severity == .error { hasErrors = true }
        findings.append(Finding(severity: severity, offset: offset, path: path, message: message))
    }

    /// What was found, in the order of the file.
    func problems(in bytes: Span<UInt8>) -> [ConfigurationProblem] {
        var (line, column, position) = (1, 1, 0)
        // Finds each place from the one before, so many problems cost one pass. The sort is stable.
        return findings.sorted { $0.offset < $1.offset }.map { finding in
            while position < min(finding.offset, bytes.count) {
                let byte = bytes[position]
                position += 1
                if byte == 0x0A || (byte == 0x0D && !(position < bytes.count && bytes[position] == 0x0A)) {
                    (line, column) = (line + 1, 1)
                } else if byte & 0xC0 != 0x80 {
                    column += 1
                }
            }
            return ConfigurationProblem(
                severity: finding.severity, line: line, column: column, path: ShownText.path(finding.path),
                message: finding.message)
        }
    }

    // MARK: The file

    /// Returns `nil` if there is any error.
    mutating func read(_ bytes: Span<UInt8>) -> MailConfiguration? {
        let root: Node
        do throws(JSONReader.Failure) {
            let (value, repeatedKeys) = try JSONReader.read(bytes)
            for failure in repeatedKeys { report(failure) }
            root = Node(value: value, path: [], start: value.offset)
        } catch {
            report(error)
            return nil
        }

        // First, because the keys of another version may be others.
        if case .object(let members) = root.value.content, let version = members.first(where: { $0.key == Array("version".utf8) }),
           case .integer(let number) = version.value.content, number != MailConfiguration.version {
            error(
                "this PhotonMail reads version \(MailConfiguration.version) of the file",
                at: child(version, of: root))
            return nil
        }
        let none = "; write {} if there are none"
        guard let fields = fields(of: root, [
            Key("version", "; write \(MailConfiguration.version)"), Key("groups", none), Key("accounts", none),
            Key("agents", none), Key("roles", none), Key("listen", nil), Key("dataFolder", nil),
            Key("people", nil), Key("signIn", nil),
        ]) else { return nil }
        if let version = fields["version"] { _ = integer(version) }

        var groups = table(fields["groups"], "group") { $0.group($1, $2) }
        let signIn = fields["signIn"].flatMap { self.signIn($0) }
        // `nil` if the file names none. Then accounts belong to nobody.
        var people = fields["people"].map { node in table(node, "person") { $0.person($1, $2, providers: signIn?.providers) } }
        if let people, let node = fields["people"] { checkPeople(people, hasSignIn: fields["signIn"] != nil, at: node) }
        var accounts = table(fields["accounts"], "account") { $0.account($1, $2, people: &people) }
        var roles = table(fields["roles"], "role") { $0.role($1, $2, groups: &groups, accounts: &accounts) }
        let agents = table(fields["agents"], "agent") { $0.agent($1, $2, roles: &roles) }
        refuseEqualNames(accounts, "account")
        refuseEqualNames(agents, "agent")
        let ownAgents = agents.values.isEmpty || people == nil ? agents.values : separatePeople(agents, accounts, people?.values ?? [])
        // After the agents, because it depends on their tokens.
        let listening = fields["listen"].flatMap { listening($0) }
        let dataFolder = fields["dataFolder"].flatMap { folderPath($0) }
        requireLimits(roles, accounts, hasDataFolder: fields["dataFolder"] != nil, at: root)
        if let signIn, let node = fields["signIn"] {
            check(signIn, listening, isListening: fields["listen"] != nil, hasDataFolder: fields["dataFolder"] != nil, at: node)
            if people?.entries.isEmpty != false {
                warn(
                    "nobody is in \"people\", so nobody gets in. Sign in once at \(signIn.address)\(PeoplePaths.home), and photonmail serve says "
                        + "what to write there", at: node)
            }
        }

        guard !hasErrors else { return nil }
        warnAboutUnused(groups, "no role uses this group")
        warnAboutUnused(accounts, "no role uses this account")
        warnAboutUnused(roles, "no agent has this role")
        if let people { warnAboutUnused(people, "no account belongs to this person") }
        return MailConfiguration(
            groups: groups.values, accounts: accounts.values, roles: roles.values, agents: ownAgents,
            listening: listening, dataFolder: dataFolder, people: people?.values ?? [], signIn: signIn)
    }

    /// Whoever may send needs the limit of the account, and the folder where recipients are counted. There is no
    /// default, as for everything that limits access.
    private mutating func requireLimits(
        _ roles: Table<Role>, _ accounts: Table<MailConfiguration.Account>, hasDataFolder: Bool, at root: Node
    ) {
        let senders = roles.values.filter { $0.sending != nil }
        for account in accounts.entries {
            // Without a value, something else in the account is wrong and was reported.
            guard let value = account.value, value.limit == nil,
                  let role = senders.first(where: { $0.account == value.name }) else { continue }
            error(
                "\"recipientsPerDay\" is missing: the role \(ShownText.shortened(role.name)) may send for this account, so say to how "
                    + "many recipients all agents together may send in a day, from 1 to \(SendLimits.ceiling); for example "
                    + "\"recipientsPerDay\": \(AccountLimit.standard.recipientsPerDay)", at: account.node)
        }
        if !hasDataFolder, let role = senders.first {
            error(
                "\"dataFolder\" is missing: the role \(ShownText.shortened(role.name)) may send, and PhotonMail counts recipients in a "
                    + "folder of its own; for example \"dataFolder\": \"/var/lib/photonmail\"", at: root)
        }
    }

    private mutating func report(_ failure: JSONReader.Failure) {
        let message = switch failure.problem {
        case .tooLarge(let limit): "the file is larger than \(limit) bytes"
        case .tooDeep(let limit): "more than \(limit) objects and lists are inside each other"
        case .tooManyValues(let limit): "the file has more than \(limit) values"
        case .endsTooEarly: "the file ends too early"
        case .expected(.value): "expected a value; text needs double quotes"
        case .expected(.key): "expected a key in double quotes; there is no comma after the last one"
        case .expected(.colon): "expected a colon after the key"
        case .expected(.commaOrEnd): "expected a comma or the end of the object or list"
        case .expected(.end): "expected nothing more after the end of the object"
        case .byteOrderMark: "the file starts with a byte order mark; save it as UTF-8 without one"
        case .notUTF8: "this isn't UTF-8"
        case .controlCharacterInString: "text can't have a line end, a tab or another control character in it"
        case .unknownEscape: "there is no such escape in JSON"
        case .loneSurrogate: "this is half of a character (a lone surrogate)"
        case .notAPlainInteger: "a number must be plain, such as 20: no fraction, exponent or leading zero"
        case .integerTooLarge: "the number is too large"
        case .repeatedKey: "this key is in the object already"
        }
        report(.error, message, offset: failure.offset, path: failure.path)
    }

    // MARK: Groups, accounts, roles and agents

    private mutating func group(_ name: String, _ node: Node) -> PeopleGroup? {
        guard let members = rules(node) else { return nil }
        return checked(at: node) { () throws(RoleError) in try PeopleGroup(name: name, members: members) }
    }

    private mutating func account(
        _ name: String, _ node: Node, people: inout Table<MailConfiguration.Person>?
    ) -> MailConfiguration.Account? {
        let accountName = checked(at: node) { () throws(RoleError) in try AccountName(name) }
        guard let fields = fields(of: node, [
            Key("address"), Key("user"), Key("imap"), Key("smtp"), Key("recipientsPerDay", nil), Key("person", nil),
        ]) else { return nil }
        let person = self.person(of: node, fields["person"], in: &people)
        let address = fields["address"].flatMap { address($0) }
        let user = fields["user"].flatMap { plainText($0, limit: 256) }
        let imap = fields["imap"].flatMap { server($0, portsWithoutTLS: [143]) }
        let smtp = fields["smtp"].flatMap { server($0, portsWithoutTLS: [25, 587]) }
        var limit: AccountLimit?
        if let node = fields["recipientsPerDay"], let number = integer(node) {
            limit = AccountLimit(recipientsPerDay: number)
            if limit == nil { error("must be from 1 to \(SendLimits.ceiling)", at: node) }
        }
        guard let accountName, let address, let user, let imap, let smtp, (limit != nil) == (fields["recipientsPerDay"] != nil),
              (person != nil) == (people != nil)
        else { return nil }
        return .init(name: accountName, address: address, user: user, imap: imap, smtp: smtp, limit: limit, person: person)
    }

    // MARK: People

    /// The most people in a file.
    static let peopleLimit = 100

    /// Every account belongs to exactly one person, if the file names any.
    private mutating func person(of account: Node, _ node: Node?, in people: inout Table<MailConfiguration.Person>?) -> String? {
        guard var table = people else {
            if let node { error("the file has no \"people\", so an account can't belong to one", at: node) }
            return nil
        }
        guard let node else {
            error("\"person\" is missing: write whose account it is, with a name from \"people\"", at: account)
            return nil
        }
        guard let name = text(node) else { return nil }
        let found = use(name, "person", in: &table, at: node)
        people = table
        return found?.name
    }

    /// - Parameter providers: `nil` if they couldn't be read, which was reported.
    private mutating func person(
        _ name: String, _ node: Node, providers: [MailConfiguration.SignInSettings.Provider]?
    ) -> MailConfiguration.Person? {
        if let problem = Self.problem(inPlainText: name, limit: Role.nameLimit) {
            report(.error, "the name of a person " + problem, offset: node.start, path: node.path)
        }
        guard let fields = fields(of: node, [
            Key("issuer", "; photonmail serve says what to write when somebody signs in who isn't in the file"),
            Key("subject", "; photonmail serve says what to write when somebody signs in who isn't in the file"),
            Key("owner", nil), Key("revoked", nil),
        ]) else { return nil }
        let issuer = fields["issuer"].flatMap { text($0) }
        if let issuer, let node = fields["issuer"], let providers, !providers.contains(where: { $0.issuer == issuer }) {
            error(
                "no provider in \"signIn\" has this issuer; it must be written exactly as there"
                    + (ShownText.nearest(to: issuer, in: providers.lazy.map(\.issuer)).map { "; did you mean \(ShownText.shortened($0))?" } ?? ""),
                at: node)
        }
        var subject = fields["subject"].flatMap { plainText($0, limit: 255) }
        if let text = subject, let node = fields["subject"], !text.utf8.allSatisfy({ $0 < 0x7F }) || text.contains("@") {
            // Some providers do have an `@` in it, so that alone is no mistake.
            if text.contains("@") {
                warn("this looks like an email address; it must be the ID that the provider has for the person (its \"sub\")", at: node)
            } else {
                error("must be the ID that the provider has for the person, which has only ASCII characters", at: node)
                subject = nil
            }
        }
        let isOwner = fields["owner"].map { boolean($0) } ?? false
        let isRevoked = fields["revoked"].map { boolean($0) } ?? false
        guard let issuer, let subject, let isOwner, let isRevoked else { return nil }
        return .init(name: name, id: PersonID(issuer: issuer, subject: subject), isOwner: isOwner, isRevoked: isRevoked)
    }

    private mutating func checkPeople(_ people: Table<MailConfiguration.Person>, hasSignIn: Bool, at node: Node) {
        refuseEqualNames(people, "person")
        guard !people.isUnreadable, !people.entries.isEmpty else { return }
        if people.entries.count > Self.peopleLimit { error("there can't be more than \(Self.peopleLimit) people", at: node) }
        if !hasSignIn { error("\"signIn\" is missing: it says where people sign in", at: node) }
        var seen: [PersonID: String] = [:]
        for entry in people.entries {
            guard let person = entry.value else { continue }
            if let other = seen.updateValue(person.name, forKey: person.id) {
                error("this is the same person as \(ShownText.shortened(other)): the issuer and the subject are the same", at: entry.node)
            }
        }
        // Without a value, something else in the entry is wrong and was reported.
        let owners = people.values.filter(\.isOwner)
        if people.values.count == people.entries.count, owners.count != 1 {
            error(
                owners.isEmpty
                    ? "nobody is the owner of this server; write \"owner\": true for the person who may turn sending on again after it was stopped"
                    : "only one person can be the owner of this server", at: node)
        }
    }

    /// An agent belongs to one person, so that nobody's agent sees the mail of another. Returns the agents, those of
    /// people who are shut out without a token that works.
    private mutating func separatePeople(
        _ agents: Table<MailConfiguration.Agent>, _ accounts: Table<MailConfiguration.Account>, _ people: [MailConfiguration.Person]
    ) -> [MailConfiguration.Agent] {
        var owners: [AccountName: String] = [:]
        for account in accounts.values { owners[account.name] = account.person }
        let revoked = Set(people.filter(\.isRevoked).map(\.name))
        var result: [MailConfiguration.Agent] = []
        for entry in agents.entries {
            guard let agent = entry.value else { continue }
            var names: [String] = []
            for name in agent.roles.compactMap({ owners[$0.account] }) where !names.contains(name) { names.append(name) }
            if names.count > 1 {
                error(
                    "the agent has roles for accounts of \(ShownText.shortened(names[0])) and \(ShownText.shortened(names[1])); "
                        + "an agent can only use the accounts of one person", at: entry.node)
            }
            guard names.contains(where: revoked.contains) else {
                result.append(agent)
                continue
            }
            validTokenCount -= agent.tokens.count
            result.append(.init(name: agent.name, roles: agent.roles, revokedTokens: agent.revokedTokens + agent.tokens.map(\.agent.tokenID)))
        }
        return result
    }

    // MARK: Signing in

    private mutating func signIn(_ node: Node) -> MailConfiguration.SignInSettings? {
        guard let fields = fields(of: node, [
            Key("address", "; write how browsers reach PhotonMail, such as https://mail.example.com:8443"), Key("providers"),
        ]) else { return nil }
        var address = fields["address"].flatMap { text($0) }
        if let text = address, let node = fields["address"], Self.webAddress(text) == nil {
            error("must be like https://mail.example.com:8443: https, a name in lower case, and nothing after the port", at: node)
            address = nil
        }
        let providers = fields["providers"].map { table($0, "provider") { $0.provider($1, $2) } }
        if let providers, let node = fields["providers"], !providers.isUnreadable {
            if providers.entries.isEmpty { error("at least one provider is needed", at: node) }
            if providers.entries.count > 10 { error("there can't be more than 10 providers", at: node) }
            var seen: Set<String> = []
            for entry in providers.entries {
                guard let provider = entry.value, !seen.insert(provider.issuer).inserted else { continue }
                error("another provider has this issuer already", at: entry.node)
            }
        }
        guard let address, let providers, providers.values.count == providers.entries.count, !providers.isUnreadable else { return nil }
        return .init(address: address, providers: providers.values)
    }

    private mutating func provider(_ name: String, _ node: Node) -> MailConfiguration.SignInSettings.Provider? {
        let isName = (1...64).contains(name.utf8.count) && name.utf8.allSatisfy { byte in
            switch byte {
            case 0x30...0x39, 0x61...0x7A, 0x2D: true
            default: false
            }
        }
        if !isName {
            report(
                .error, "the name of a provider is part of an address, so it can only have lower case letters, digits and -",
                offset: node.start, path: node.path)
        }
        guard let fields = fields(of: node, [Key("issuer"), Key("clientID")]) else { return nil }
        let issuer = fields["issuer"].flatMap { text($0) }
        let clientID = fields["clientID"].flatMap { plainText($0, limit: 256) }
        guard isName, let issuer, let clientID, let place = fields["issuer"] else { return nil }
        // Never without TLS, not even on this machine: another program could take the provider's port while it isn't
        // running, and then sign in as anybody.
        guard (try? ProviderConfiguration(name: name, issuer: issuer, clientID: clientID)) != nil else {
            error("must be the https address of the provider, exactly as it writes it itself, without a query", at: place)
            return nil
        }
        return .init(name: name, issuer: issuer, clientID: clientID)
    }

    /// People use browsers, which keep the cookies of a sign-in only with HTTPS.
    private mutating func check(
        _ signIn: MailConfiguration.SignInSettings, _ listening: MailConfiguration.Listening?, isListening: Bool, hasDataFolder: Bool, at node: Node
    ) {
        if !hasDataFolder {
            error("\"dataFolder\" is missing: PhotonMail keeps the secrets for signing in there; for example \"dataFolder\": \"/var/lib/photonmail\"", at: node)
        }
        guard isListening, let listening, let (host, port) = Self.webAddress(signIn.address) else { return }
        if listening.tls == nil {
            error("signing in needs HTTPS: \"certificate\" and \"privateKey\" are missing in \"listen\"", at: node)
        }
        if !(listening.names.isEmpty ? ["localhost"] : listening.names).contains(host) {
            error("the name in \"address\" must be one of the \"names\" in \"listen\"", at: node)
        }
        if listening.port != 0, listening.port != port {
            error("\"address\" leads to port \(port), but \"listen\" says \(listening.port)", at: node)
        }
    }

    /// The name and the port of an address like `https://mail.example.com:8443`, or `nil` if it is anything else.
    private static func webAddress(_ text: String) -> (host: String, port: UInt16)? {
        guard text.hasPrefix("https://"), text == text.lowercased() else { return nil }
        let parts = text.dropFirst(8).split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard let host = parts.first, isServerName(String(host)) else { return nil }
        guard parts.count == 2 else { return (String(host), 443) }
        // Browsers leave out the usual port, and compare the whole address.
        guard let port = UInt16(parts[1]), port > 0, port != 443, String(port) == parts[1] else { return nil }
        return (String(host), port)
    }

    private mutating func server(_ node: Node, portsWithoutTLS: Set<Int>) -> MailConfiguration.Server? {
        guard let fields = fields(of: node, [Key("server"), Key("port")]) else { return nil }
        var name = fields["server"].flatMap { text($0) }
        if let text = name, let node = fields["server"], !Self.isServerName(text) {
            error("must be the name of a server, such as mail.example.com, without a port or an address", at: node)
            name = nil
        }
        var port: UInt16?
        if let node = fields["port"], let number = integer(node) {
            if number > 0 { port = UInt16(exactly: number) }
            if port == nil { error("must be a port from 1 to 65535", at: node) }
            if portsWithoutTLS.contains(number) {
                warn("servers usually start without TLS on port \(number), and PhotonMail needs TLS from the start", at: node)
            }
        }
        guard let name, let port else { return nil }
        return .init(name: name, port: port)
    }

    private mutating func role(
        _ name: String, _ node: Node, groups: inout Table<PeopleGroup>,
        accounts: inout Table<MailConfiguration.Account>
    ) -> Role? {
        guard let fields = fields(of: node, [
            Key("account"), Key("actions"), Key("folders", "; list them, or write \"any\""),
            Key("people", "; list groups, or write \"anyone\""),
            Key("age", "; write {\"days\": 30}, for example, or \"any\""), Key("send", nil),
        ]) else { return nil }

        // Every part is read before any is needed, so that all mistakes are reported.
        var account: AccountName?
        if let node = fields["account"], let name = text(node) {
            account = use(name, "account", in: &accounts, at: node)?.name
        }
        let actions = fields["actions"].flatMap { actions($0) }
        let folders = fields["folders"].flatMap { folders($0) }
        let people = fields["people"].flatMap { people($0, groups: &groups) }
        let age = fields["age"].flatMap { age($0) }
        let sending = fields["send"].flatMap { sending($0) }
        if let actions {
            if actions.contains(.send), fields["send"] == nil {
                error("\"send\" is missing: the role may send, so say to whom and with which approval", at: node)
            }
            if !actions.contains(.send), let send = fields["send"] {
                error("the role has limits on sending, but \"send\" isn't in its actions", at: send)
            }
        }
        guard let account, let actions, let folders, let people, let age,
              actions.contains(.send) == (sending != nil), (fields["send"] != nil) == (sending != nil)
        else { return nil }
        return checked(at: node) { () throws(RoleError) in
            try Role(
                name: name, account: account, actions: actions, folders: folders, people: people, age: age,
                sending: sending)
        }
    }

    private mutating func actions(_ node: Node) -> Set<Action>? {
        guard let actions = list(of: Action.self, node, "actions", key: { Array($0.rawValue.utf8) }, element: { reader, node in
            guard let text = reader.text(node) else { return nil }
            if let action = Action(rawValue: text) { return action }
            reader.error(Self.unknown("action", text, Action.allCases.map(\.rawValue)), at: node)
            return nil
        }) else { return nil }
        if actions.isEmpty { warn("the role has no actions, so it can do nothing", at: node) }
        return Set(actions)
    }

    private mutating func folders(_ node: Node) -> Role.Folders? {
        if isWord("any", node) { return .any }
        guard let names = list(of: FolderName.self, node, "folders, or \"any\"", key: { Array($0.description.utf8) }, element: { reader, node in
            guard let text = reader.text(node) else { return nil }
            return reader.checked(at: node) { () throws(RoleError) in try FolderName(text) }
        }) else { return nil }
        if names.count > Role.folderLimit {
            error(Self.words(for: .tooMany(.folders, limit: Role.folderLimit)), at: node)
            return nil
        }
        warnAboutLookalikes(names.map { ($0.description, node) }, "folder")
        return .only(Set(names))
    }

    private mutating func people(_ node: Node, groups: inout Table<PeopleGroup>) -> Role.People? {
        if isWord("anyone", node) { return .anyone }
        var table = groups
        let found = list(of: PeopleGroup.self, node, "groups, or \"anyone\"", key: { Array($0.name.utf8) }, element: { reader, node in
            guard let text = reader.text(node) else { return nil }
            return reader.use(text, "group", in: &table, at: node)
        })
        groups = table
        guard let found else { return nil }
        if found.count > Role.groupLimit {
            error(Self.words(for: .tooMany(.groups, limit: Role.groupLimit)), at: node)
            return nil
        }
        return .only(found)
    }

    private mutating func age(_ node: Node) -> Role.Age? {
        if isWord("any", node) { return .any }
        guard case .object = node.value.content else {
            error("must be \"any\" or an object such as {\"days\": 30}", at: node)
            return nil
        }
        guard let days = fields(of: node, [Key("days")])?["days"], let number = integer(days) else { return nil }
        let day: Int64 = 24 * 60 * 60
        guard (1...Role.ageLimit / day).contains(Int64(number)) else {
            error("must be from 1 to \(Role.ageLimit / day) days", at: days)
            return nil
        }
        return .atMost(seconds: Int64(number) * day)
    }

    private mutating func sending(_ node: Node) -> SendLimits? {
        guard let fields = fields(of: node, [
            Key("recipients", "; list addresses and domains, or write \"anyone\""),
            Key("approval", "; write \"always\" or \"never\""), Key("replyOnly", "; write true or false"),
            Key("recipientsPerMessage", nil), Key("recipientsPerHour", nil), Key("recipientsPerDay", nil),
        ]) else { return nil }

        var recipients: SendLimits.Recipients?
        if let node = fields["recipients"] {
            recipients = isWord("anyone", node) ? .anyone : rules(node, or: "anyone").map { .only($0) }
        }
        var approval: SendLimits.Approval?
        if let node = fields["approval"] {
            if isWord("always", node) { approval = .always }
            else if isWord("never", node) { approval = .never }
            else { error("must be \"always\" or \"never\"", at: node) }
        }
        let repliesOnly = fields["replyOnly"].flatMap { boolean($0) }

        var isValid = true
        /// A number that is missing keeps the default of `SendLimits`.
        func number(_ key: String, _ reader: inout Self) -> Int? {
            guard let node = fields[key] else { return nil }
            guard let number = reader.integer(node) else {
                isValid = false
                return nil
            }
            if (1...SendLimits.ceiling).contains(number) { return number }
            reader.error("must be from 1 to \(SendLimits.ceiling)", at: node)
            isValid = false
            return nil
        }
        let perMessage = number("recipientsPerMessage", &self)
        let perHour = number("recipientsPerHour", &self)
        let perDay = number("recipientsPerDay", &self)
        guard isValid, let recipients, let approval, let repliesOnly else { return nil }
        return checked(at: fields["recipients"] ?? node) { () throws(RoleError) in
            let defaults = try SendLimits(recipients: recipients, repliesOnly: repliesOnly, approval: approval)
            return try SendLimits(
                recipients: recipients, repliesOnly: repliesOnly, approval: approval,
                recipientsPerMessage: perMessage ?? defaults.recipientsPerMessage,
                recipientsPerHour: perHour ?? defaults.recipientsPerHour,
                recipientsPerDay: perDay ?? defaults.recipientsPerDay)
        }
    }

    private mutating func agent(
        _ name: String, _ node: Node, roles: inout Table<Role>
    ) -> MailConfiguration.Agent? {
        if let problem = Self.problem(inPlainText: name, limit: Role.nameLimit) {
            report(.error, "the name of an agent " + problem, offset: node.start, path: node.path)
        }
        guard let fields = fields(of: node, [Key("roles"), Key("tokens", nil)]) else { return nil }
        // Before the roles, so that mistakes in both are reported.
        let tokens = fields["tokens"].map { self.tokens($0, of: name) } ?? []
        guard let list = fields["roles"] else { return nil }
        var table = roles
        var accounts: [AccountName: String] = [:]
        let found = self.list(of: Role.self, list, "roles", key: { Array($0.name.utf8) }, element: { reader, node in
            guard let text = reader.text(node), let role = reader.use(text, "role", in: &table, at: node) else {
                return nil
            }
            if let other = accounts[role.account], !other.utf8.elementsEqual(role.name.utf8) {
                reader.error(
                    "the agent already has the role \(ShownText.shortened(other)) for the same account; "
                        + "it can have one role for each account", at: node)
                return nil
            }
            accounts[role.account] = role.name
            return role
        })
        roles = table
        guard let found, let tokens else { return nil }
        if found.isEmpty { warn("the agent has no role, so it can do nothing", at: list) }
        return .init(
            name: name, roles: found, tokens: tokens.filter { !$0.isRevoked }.map(\.token),
            revokedTokens: tokens.filter(\.isRevoked).map(\.token.agent.tokenID))
    }

    private mutating func tokens(_ node: Node, of agent: String) -> [(token: StoredToken, isRevoked: Bool)]? {
        list(of: (token: StoredToken, isRevoked: Bool).self, node, "tokens, each with id and sha256",
             key: { Array($0.token.agent.tokenID.utf8) }, element: { $0.token($1, of: agent) })
    }

    /// The messages never have the value of `sha256`: it could be the token itself by mistake.
    private mutating func token(_ node: Node, of agent: String) -> (token: StoredToken, isRevoked: Bool)? {
        guard let fields = fields(of: node, [Key("id"), Key("sha256"), Key("revoked", nil)]) else { return nil }
        var id = fields["id"].flatMap { plainText($0, limit: Role.nameLimit) }
        if let text = id, let node = fields["id"] {
            if text.hasPrefix(AgentToken.prefix) {
                error("must be a name for the token, not the token; " + Self.exposedToken, at: node)
                id = nil
            } else if !tokenIDs.insert(text).inserted {
                error("another token has this ID already; an ID is never used again, also after its token is revoked", at: node)
                id = nil
            }
        }
        var hash: TokenHash?
        if let node = fields["sha256"], let text = text(node) {
            hash = TokenHash(text)
            if text.hasPrefix(AgentToken.prefix) {
                error("must be the SHA-256 of the token, not the token; " + Self.exposedToken, at: node)
            } else if hash == nil {
                error("must be the SHA-256 of the token: 64 hexadecimal digits in lower case", at: node)
            } else if let found = hash, !tokenHashes.insert(found).inserted {
                error("this token is in the file already; every token belongs to one agent and has one ID", at: node)
                hash = nil
            }
        }
        let isRevoked = fields["revoked"].map { boolean($0) } ?? false
        guard let id, let hash, let isRevoked else { return nil }
        if !isRevoked {
            validTokenCount += 1
            if validTokenCount == TokenRegistry.capacity + 1 {
                error("there can't be more than \(TokenRegistry.capacity) tokens", at: node)
            }
        }
        return (StoredToken(agent: Agent(id: AgentID(agent), tokenID: id), hash: hash), isRevoked)
    }

    private static let exposedToken = "a token that was in a file isn't secret any more, so make a new one"

    // MARK: Listening

    /// Whoever can reach the address can try to connect. So beyond this machine there have to be TLS,
    /// names and a token.
    private mutating func listening(_ node: Node) -> MailConfiguration.Listening? {
        guard let fields = fields(of: node, [
            Key("address", "; write \"127.0.0.1\" for only this machine"), Key("port"), Key("names", nil),
            Key("certificate", nil), Key("privateKey", nil),
        ]) else { return nil }
        var address: (text: String, isLoopback: Bool)?
        if let node = fields["address"], let text = text(node) {
            address = Self.address(text)
            if address == nil { error("must be an IP address of this machine, such as 127.0.0.1, without a port", at: node) }
        }
        var port: UInt16?
        if let node = fields["port"], let number = integer(node) {
            port = UInt16(exactly: number)
            if port == nil { error("must be a port from 1 to 65535, or 0 for a free one", at: node) }
        }
        let names = fields["names"].map { hostNames($0) } ?? []
        let certificate = fields["certificate"].flatMap { filePath($0) }
        let privateKey = fields["privateKey"].flatMap { filePath($0) }
        for (one, other) in [("certificate", "privateKey"), ("privateKey", "certificate")]
        where fields[one] != nil && fields[other] == nil {
            error("\"\(other)\" is missing: TLS needs both files", at: node)
        }

        if let address, !address.isLoopback {
            let start = "other machines can reach \(address.text), so "
            if fields["certificate"] == nil, fields["privateKey"] == nil {
                error(start + "\"certificate\" and \"privateKey\" are needed: tokens and mail never travel without TLS", at: node)
            }
            if names?.isEmpty == true {
                error(start + "\"names\" is needed: list the names that agents use for this machine", at: node)
            }
            if validTokenCount == 0, !isServing {
                error(start + "at least one agent needs a token that isn't revoked", at: node)
            }
        }
        guard let address, let port, let names,
              (certificate != nil) == (fields["certificate"] != nil), (privateKey != nil) == (fields["privateKey"] != nil)
        else { return nil }
        var tls: MailConfiguration.Listening.TLSFiles?
        if let certificate, let privateKey { tls = .init(certificate: certificate, privateKey: privateKey) }
        return .init(address: address.text, port: port, isLoopback: address.isLoopback, names: names, tls: tls)
    }

    private mutating func hostNames(_ node: Node) -> [String]? {
        list(of: String.self, node, "names, such as mail.example.com", key: { Array($0.utf8) }, element: { reader, node in
            guard let text = reader.text(node) else { return nil }
            if Self.isServerName(text) { return text.lowercased() }
            reader.error("must be a name such as mail.example.com, without https://, a port or an address", at: node)
            return nil
        })
    }

    private mutating func filePath(_ node: Node) -> String? {
        guard let path = plainText(node, limit: 1024) else { return nil }
        guard path.contains("-----BEGIN") else { return path }
        error("must be the path of a file, not what is in it", at: node)
        return nil
    }

    /// Not from the folder of the file, because the ledger must stay the same one when the file is moved: a new
    /// one would have the whole budget.
    private mutating func folderPath(_ node: Node) -> String? {
        guard var path = filePath(node) else { return nil }
        while path.utf8.last == 0x2F { path.removeLast() }
        let parts = path.utf8.split(separator: 0x2F)
        if path.utf8.first == 0x2F, !parts.contains(where: { $0.elementsEqual(".".utf8) || $0.elementsEqual("..".utf8) }) { return path }
        error("must be the absolute path of a folder, such as /var/lib/photonmail, without ~, . or ..", at: node)
        return nil
    }

    /// The address in its usual form, or `nil` if it isn't one. An IPv4 address written as IPv6 doesn't
    /// count as loopback, so it needs more, not less.
    private static func address(_ text: String) -> (text: String, isLoopback: Bool)? {
        guard !text.utf8.contains(0) else { return nil }
        for family in [AF_INET, AF_INET6] {
            var bytes = [UInt8](repeating: 0, count: family == AF_INET ? 4 : 16)
            guard inet_pton(family, text, &bytes) == 1 else { continue }
            var usual = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(family, bytes, &usual, socklen_t(usual.count)) != nil else { return nil }
            let isLoopback = family == AF_INET ? bytes[0] == 127 : bytes == [UInt8](repeating: 0, count: 15) + [1]
            let address = String(decoding: usual.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
            // Some software reads a number with a leading zero as octal, so it would be another address.
            guard family == AF_INET6 || address == text else { return nil }
            return (address, isLoopback)
        }
        return nil
    }

    // MARK: Addresses

    /// A list of addresses and domains.
    private mutating func rules(_ node: Node, or word: String? = nil) -> [AddressRule]? {
        let what = "addresses and domains" + (word.map { ", or \"\($0)\"" } ?? "")
        return list(of: AddressRule.self, node, what, key: { rule in
            switch rule.kind {
            case .address(let address): Array(address.description.utf8).map(ASCII.lowercased)
            case .domain(let domain): domain
            // No domain has a space.
            case .domainAndSubdomains(let domain): [0x20] + domain
            }
        }, element: { $0.rule($1) })
    }

    private mutating func rule(_ node: Node) -> AddressRule? {
        if case .object = node.value.content {
            guard let fields = fields(of: node, [Key("domain"), Key("subdomains", "; write true or false")]) else {
                return nil
            }
            let domain = fields["domain"].flatMap { text($0) }
            let subdomains = fields["subdomains"].flatMap { boolean($0) }
            guard let domain, let subdomains, let place = fields["domain"] else { return nil }
            warnAboutLookalikes(domain, at: place)
            return checked(at: place) { () throws(RoleError) in
                try AddressRule.domain(domain, includingSubdomains: subdomains)
            }
        }
        guard case .string = node.value.content, let text = text(node) else {
            error("must be an address, or an object such as {\"domain\": \"example.com\", \"subdomains\": false}", at: node)
            return nil
        }
        warnAboutLookalikes(text, at: node)
        return checked(at: node) { () throws(RoleError) in try AddressRule.address(text) }
    }

    /// A copied address can have a letter of another script that looks like a plain one, and be somebody else's.
    private mutating func warnAboutLookalikes(_ text: String, at node: Node) {
        let others = text.unicodeScalars.filter { !$0.isASCII }
        guard !others.isEmpty else { return }
        let codes = others.prefix(5).map { "U+" + String(repeating: "0", count: max(0, 4 - String($0.value, radix: 16).count)) + String($0.value, radix: 16, uppercase: true) }
        warn("has characters that aren't plain letters, digits or signs (\(codes.joined(separator: ", "))\(others.count > 5 ? ", ..." : "")); make sure that it is who you mean", at: node)
    }

    private mutating func address(_ node: Node) -> EmailAddress? {
        guard let text = text(node) else { return nil }
        let rule = checked(at: node) { () throws(RoleError) in try AddressRule.address(text) }
        guard case .address(let address)? = rule?.kind else { return nil }
        return address
    }

    // MARK: Names

    private mutating func table<Value>(
        _ node: Node?, _ kind: String, read: (inout Self, String, Node) -> Value?
    ) -> Table<Value> {
        var table = Table<Value>()
        guard let node, case .object(let members) = node.value.content else {
            if let node { error("must be an object with a name for each \(kind)", at: node) }
            table.isUnreadable = true
            return table
        }
        for member in members {
            let node = child(member, of: node)
            let name = String(decoding: member.key, as: UTF8.self)
            table.positions[member.key] = table.entries.count
            table.entries.append(Named(name: name, node: node, value: read(&self, name, node)))
        }
        warnAboutLookalikes(table.entries.map { ($0.name, $0.node) }, kind)
        return table
    }

    /// Finds what `name` refers to. Returns `nil` if it doesn't exist or has a mistake of its own.
    private mutating func use<Value>(
        _ name: String, _ kind: String, in table: inout Table<Value>, at node: Node
    ) -> Value? {
        if let position = table.positions[Array(name.utf8)] {
            table.used.insert(position)
            return table.entries[position].value
        }
        if !table.isUnreadable { error(Self.unknown(kind, name, table.entries.lazy.map(\.name)), at: node) }
        return nil
    }

    private static func unknown(_ kind: String, _ name: String, _ names: some Sequence<String>) -> String {
        let message = "there is no \(kind) \(ShownText.shortened(name))"
        guard let near = ShownText.nearest(to: name, in: names) else { return message }
        // Equal as `String`, but not the same bytes.
        if near == name { return message + "; one that looks the same is spelled with other characters" }
        return message + "; did you mean \(ShownText.shortened(near))?"
    }

    private mutating func warnAboutUnused<Value>(_ table: Table<Value>, _ message: String) {
        for (position, entry) in table.entries.enumerated() where !table.used.contains(position) {
            warn(message, at: entry.node)
        }
    }

    private mutating func warnAboutLookalikes(_ names: [(name: String, node: Node)], _ kind: String) {
        var seen: [String: String] = [:]
        for (name, node) in names {
            let looks = ShownText.looks(name)
            if let other = seen[looks] {
                warn(
                    "the \(kind) \(ShownText.shortened(name)) looks like \(ShownText.shortened(other)), but is another one",
                    at: node)
            } else {
                seen[looks] = name
            }
        }
    }

    /// Names that `String` calls equal, though their bytes differ. The mail system knows accounts and
    /// agents by such names, so it would take them for the same one.
    private mutating func refuseEqualNames<Value>(_ table: Table<Value>, _ kind: String) {
        var seen: [String: String] = [:]
        for entry in table.entries {
            guard let other = seen.updateValue(entry.name, forKey: entry.name), !other.utf8.elementsEqual(entry.name.utf8) else {
                continue  // A key that is there twice was reported when the file was read.
            }
            report(
                .error, "another \(kind) has the same name, only spelled with other characters", offset: entry.node.start,
                path: entry.node.path)
        }
    }

    // MARK: Values

    private func child(_ member: JSONValue.Member, of node: Node) -> Node {
        Node(value: member.value, path: node.path + [.key(member.key)], start: member.keyOffset)
    }

    /// The values of an object, by key. Returns `nil` if it isn't an object; a missing or unknown key
    /// is only reported.
    private mutating func fields(of node: Node, _ keys: [Key]) -> [String: Node]? {
        guard case .object(let members) = node.value.content else {
            error("must be an object with " + keys.map(\.name).joined(separator: ", "), at: node)
            return nil
        }
        var fields: [String: Node] = [:]
        for member in members {
            let child = child(member, of: node)
            let name = String(decoding: member.key, as: UTF8.self)
            if keys.contains(where: { $0.name.utf8.elementsEqual(member.key) }) {
                fields[name] = child
            } else {
                report(
                    .error, Self.isSecret(member.key) ? Self.secretMessage : unknownKey(name, keys),
                    offset: member.keyOffset, path: child.path)
            }
        }
        for key in keys where fields[key.name] == nil {
            if let need = key.need { error("\"\(key.name)\" is missing\(need)", at: node) }
        }
        return fields
    }

    private func unknownKey(_ name: String, _ keys: [Key]) -> String {
        if let near = ShownText.nearest(to: name, in: keys.lazy.map(\.name)) {
            return "there is no such key; did you mean \"\(near)\"?"
        }
        return "there is no such key; here can be " + keys.map(\.name).joined(separator: ", ")
    }

    private static let secretMessage = "passwords, tokens and other secrets don't belong in this file; remove it"

    /// Whether a key looks like it names a secret, so that the message can say more than "unknown".
    private static func isSecret(_ key: [UInt8]) -> Bool {
        let letters = key.map(ASCII.lowercased).filter { (0x61...0x7A).contains($0) }
        let name = String(decoding: letters, as: UTF8.self)
        let whole: Set = ["pass", "pwd", "pw", "key", "auth"]
        let parts = ["password", "passwd", "passphrase", "passcode", "secret", "token", "credential", "apikey", "privatekey", "oauth"]
        return whole.contains(name) || parts.contains { name.contains($0) }
    }

    /// The elements of a list without those that are in it twice, which get a warning. Returns `nil`
    /// if any is wrong.
    private mutating func list<Element>(
        of _: Element.Type, _ node: Node, _ what: String, key: (Element) -> [UInt8], element read: (inout Self, Node) -> Element?
    ) -> [Element]? {
        guard case .array(let values) = node.value.content else {
            error("must be a list of \(what)", at: node)
            return nil
        }
        var elements: [Element] = []
        var seen: Set<[UInt8]> = []
        var isValid = true
        for (index, value) in values.enumerated() {
            let child = Node(value: value, path: node.path + [.index(index)], start: value.offset)
            guard let element = read(&self, child) else {
                isValid = false
                continue
            }
            if seen.insert(key(element)).inserted {
                elements.append(element)
            } else {
                warn("this is in the list already", at: child)
            }
        }
        return isValid ? elements : nil
    }

    private func isWord(_ word: String, _ node: Node) -> Bool { node.value.content == .string(Array(word.utf8)) }

    private mutating func text(_ node: Node) -> String? {
        if case .string(let bytes) = node.value.content { return String(decoding: bytes, as: UTF8.self) }
        error("must be text", at: node)
        return nil
    }

    private mutating func integer(_ node: Node) -> Int? {
        if case .integer(let number) = node.value.content { return number }
        error("must be a number", at: node)
        return nil
    }

    private mutating func boolean(_ node: Node) -> Bool? {
        if case .boolean(let value) = node.value.content { return value }
        error("must be true or false", at: node)
        return nil
    }

    private mutating func plainText(_ node: Node, limit: Int) -> String? {
        guard let text = text(node) else { return nil }
        guard let problem = Self.problem(inPlainText: text, limit: limit) else { return text }
        error(problem, at: node)
        return nil
    }

    private static func problem(inPlainText text: String, limit: Int) -> String? {
        if text.isEmpty { return "can't be empty" }
        if text.utf8.count > limit { return "can't be longer than \(limit) bytes" }
        return text.utf8.allSatisfy { $0 >= 0x20 && $0 != 0x7F } ? nil : "can't have control characters"
    }

    /// Letters, digits and `-` in parts between dots (RFC 1123 section 2.1). The last part isn't a
    /// number, so an IP address isn't a name: certificates rarely have one.
    private static func isServerName(_ name: String) -> Bool {
        let parts = name.utf8.split(separator: 0x2E, omittingEmptySubsequences: false)
        guard name.utf8.count <= 253, let last = parts.last, !last.allSatisfy({ (0x30...0x39).contains($0) }) else {
            return false
        }
        return parts.allSatisfy { part in
            (1...63).contains(part.count) && part.first != 0x2D && part.last != 0x2D && part.allSatisfy { byte in
                switch byte {
                case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D: true
                default: false
                }
            }
        }
    }

    // MARK: Errors of Policy

    private mutating func checked<Value>(at node: Node, _ make: () throws(RoleError) -> Value) -> Value? {
        do throws(RoleError) {
            return try make()
        } catch {
            self.error(Self.words(for: error), at: node)
            return nil
        }
    }

    private static func words(for error: RoleError) -> String {
        func name(_ part: RoleError.Part) -> String {
            switch part {
            case .role: "the name of a role"
            case .account: "the name of an account"
            case .folder: "the name of a folder"
            case .group: "the name of a group"
            }
        }
        switch error {
        case .empty(let part): return "\(name(part)) can't be empty"
        case .tooLong(let part, let limit): return "\(name(part)) can't be longer than \(limit) bytes"
        case .controlCharacter(let part): return "\(name(part)) can't have control characters"
        case .tooMany(let list, let limit):
            let what = switch list {
            case .folders: "folders"
            case .groups: "groups"
            case .groupMembers: "members of a group"
            case .recipients: "recipients"
            }
            return "there can't be more than \(limit) \(what)"
        case .malformedAddress:
            return "must be a bare address such as ann@example.com; "
                + "for a domain, write {\"domain\": \"example.com\", \"subdomains\": false}"
        case .malformedDomain: return "must be a bare domain such as example.com"
        case .domainTooWide: return "this is too wide to include its subdomains"
        case .ageOutOfRange(let limit): return "the age can't be more than \(limit) seconds"
        case .outOfRange(_, let limit): return "must be from 1 to \(limit)"
        case .sendNeedsLimits: return "the role may send, but has no limits on sending"
        case .limitsWithoutSend: return "the role has limits on sending, but may not send"
        case .approvalNeedsFixedRecipients:
            return "without approval, this must be a list of addresses that isn't empty and has no domains"
        }
    }
}

private enum ASCII {
    static func lowercased(_ byte: UInt8) -> UInt8 { (0x41...0x5A).contains(byte) ? byte | 0x20 : byte }
}
