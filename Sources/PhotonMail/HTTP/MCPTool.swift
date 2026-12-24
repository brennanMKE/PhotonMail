import AgentInterface

/// The tools that PhotonMail offers to models. The list is the same for every agent: what a role doesn't
/// allow is refused with a reason when it is tried.
enum MCPTool: Equatable, CaseIterable {
    /// The one that needs no mail work.
    case listAccounts
    /// The rest: reading, changing and submitting.
    case command(ReadingForm)

    static var allCases: [MCPTool] { [.listAccounts] + ReadingForm.allCases.filter { !$0.needsEventStream }.map(MCPTool.command) }

    static let server = MCPServer(
        name: "photonmail", version: PhotonMailVersion.current,
        instructions: "Access to the mail that your role allows: reading, and if the role grants it, setting flags, moving messages, saving "
            + "drafts and submitting messages to be sent. A submitted message isn't sent yet: often the owner has to approve it first, and "
            + "submission_status tells what became of it. Start with list_accounts. \(ReadingForm.notice) If something isn't found or allowed, say so, "
            + "and don't answer from other mail instead. Change something only if the user wants it. If a result says that it isn't "
            + "certain whether a change was made, don't repeat the change: tell the user.")

    init?(name: String) {
        guard let tool = Self.allCases.first(where: { $0.name == name }) else { return nil }
        self = tool
    }

    var name: String {
        switch self {
        case .listAccounts: "list_accounts"
        case .command(let form): form.rawValue
        }
    }

    private static let account = ReadingForm.Field(name: "account", kind: .text, isRequired: true, about: "A name from list_accounts.")
    /// REST has a header for this.
    private static let key = ReadingForm.Field(
        name: "idempotencyKey", kind: .key,
        about: "A new text of your choice for each change. Always give one to submit a message. If you lose the connection before the "
            + "result, call again with the same key and arguments: you get the first result, and nothing is changed twice. Works for up to 15 "
            + "minutes, unless PhotonMail restarts. For a message that was sent, or may have been, it works for at least 7 days, also after a restart.")

    /// The arguments besides those of the command itself.
    private static func extraFields(for form: ReadingForm) -> [ReadingForm.Field] { form.hints.isReadOnly ? [account] : [account, key] }

    var json: JSONOutput {
        let (title, about, schema, hints) = switch self {
        case .listAccounts:
            ("List mail accounts", "Lists the names of the mail accounts that you can use.", ReadingForm.schema(of: []), ReadingForm.Hints())
        case .command(let form): (form.title, form.about, form.schema(after: Self.extraFields(for: form)), form.hints)
        }
        var annotations: [JSONOutput.Member] = [.init("title", .string(title)), .init("readOnlyHint", .boolean(hints.isReadOnly))]
        // They mean something only for a tool that changes something.
        if !hints.isReadOnly {
            annotations += [.init("destructiveHint", .boolean(hints.isDestructive)), .init("idempotentHint", .boolean(hints.isIdempotent))]
        }
        return [
            "name": .string(name), "title": .string(title), "description": .string(about), "inputSchema": schema,
            "annotations": .object(annotations),
        ]
    }

    /// Takes the account and the key out of the arguments. The rest is the same as in REST.
    static func split(
        _ arguments: JSONValue?, for form: ReadingForm
    ) throws(ArgumentProblem) -> (account: [UInt8], key: String?, rest: JSONValue?) {
        // Checks the names of all arguments at once.
        let checked = try Arguments(arguments, extraFields(for: form) + form.fields, refused: form.refusedArguments)
        let name = Array((try checked.text(account.name) ?? "").utf8)
        return (name, try checked.text(key.name), arguments?.removing(account.name).removing(key.name))
    }
}
