import AgentInterface

/// The tools that PhotonMail offers to models. The list is the same for every agent: what a role doesn't
/// allow is refused with a reason when it is tried.
enum MCPTool: Equatable, CaseIterable {
    /// The one that needs no mail work.
    case listAccounts
    case read(ReadingForm)

    static var allCases: [MCPTool] { [.listAccounts] + ReadingForm.allCases.map(MCPTool.read) }

    static let server = MCPServer(
        name: "photonmail", version: PhotonMailVersion.current,
        instructions: "Read-only access to the mail that your role allows. Start with list_accounts. \(ReadingForm.notice) If something isn't "
            + "found or allowed, say so, and don't answer from other mail instead.")

    init?(name: String) {
        guard let tool = Self.allCases.first(where: { $0.name == name }) else { return nil }
        self = tool
    }

    var name: String {
        switch self {
        case .listAccounts: "list_accounts"
        case .read(let form): form.rawValue
        }
    }

    private static let account = ReadingForm.Field(name: "account", kind: .text, isRequired: true, about: "A name from list_accounts.")

    var json: JSONOutput {
        let (title, about, schema) = switch self {
        case .listAccounts: ("List mail accounts", "Lists the names of the mail accounts that you can use.", ReadingForm.schema(of: []))
        case .read(let form): (form.title, form.about, form.schema(after: [Self.account]))
        }
        return [
            "name": .string(name), "title": .string(title), "description": .string(about), "inputSchema": schema,
            "annotations": ["title": .string(title), "readOnlyHint": .boolean(true)],
        ]
    }

    /// Takes the account out of the arguments. The rest is the same as in REST.
    static func account(in arguments: JSONValue?, for form: ReadingForm) throws(ArgumentProblem) -> (name: [UInt8], rest: JSONValue?) {
        // Checks the names of all arguments at once.
        let checked = try Arguments(arguments, [account] + form.fields)
        let name = Array((try checked.text(account.name) ?? "").utf8)
        return (name, arguments?.removing(account.name))
    }
}
