import HTTPCore
import MailCore
import OpenIDConnect
import Outbox
import Policy

/// The pages that somebody sees after signing in. All of them show only what belongs to this person, also to the owner of the
/// server.
///
/// They only read what is in memory, and wait for no mail work and no disk.
struct PeoplePages: HTTPHandler {
    /// The most bytes of a message's text on a page.
    static let textLimit = 256 * 1024
    /// The most messages in the list of those that ended.
    static let endedLimit = 100

    let home: String
    let people: PeopleAccess
    let submissions: Submissions?

    func handle(_ request: HTTPRequest, context: RequestContext) async throws -> HTTPResponse {
        // Asked again, because the configuration may have changed since the session was checked.
        guard let session = context.session, let member = people.directory.member(PersonID(session.identity)) else {
            return Self.problem(.forbidden, "You have no access here.")
        }
        let path = request.string(of: request.path)
        guard path != home else {
            guard request.method == .get else { return Self.wrongMethod("GET") }
            return overview(for: member)
        }
        let parts = path.dropFirst(home.count + 1).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0] == "messages" else { return Self.notFound }
        guard request.method == .get else { return Self.wrongMethod("GET") }
        guard let item = item(parts[1], of: member) else { return Self.notFound }
        return message(item)
    }

    // MARK: What belongs to a person

    private func items(of member: Member) -> [MessageOutbox.Item] {
        (people.outbox?.items() ?? []).filter { member.accounts.contains($0.submitter.account) }.sorted { $0.timeLeft < $1.timeLeft }
    }

    /// `nil` also for a message of somebody else, so nobody learns that there is one.
    private func item(_ id: Substring, of member: Member) -> MessageOutbox.Item? { items(of: member).first { $0.id.description == id } }

    // MARK: Pages

    private func overview(for member: Member) -> HTTPResponse {
        var page = HTMLPage(title: "Your mail")
        page.markup("<p>Signed in as ")
        page.text(member.person.name)
        page.markup(". <form method=\"post\" action=\"")
        page.path(home, "/sign-out")
        page.markup("\"><button>Sign out</button></form></p>")

        page.markup("<h2>Messages that wait</h2>")
        let items = items(of: member)
        if items.isEmpty {
            page.markup("<p>None.</p>")
        } else {
            page.markup("<table><tr><th>Subject</th><th>To</th><th>From</th><th>Agent</th><th>State</th></tr>")
            for item in items {
                page.markup("<tr><td><a href=\"")
                page.path(home, "/messages/")
                page.path(item.id.description)
                page.markup("\">")
                if item.preview.subject.isEmpty { page.markup("(no subject)") } else { page.text(item.preview.subject) }
                page.markup("</a></td><td>")
                let count = item.preview.to.count + item.preview.cc.count + item.preview.bcc.count
                if let first = (item.preview.to + item.preview.cc).first?.address ?? item.preview.bcc.first { page.text(first.description) }
                if count > 1 {
                    page.markup(" and ")
                    page.number(count - 1)
                    page.markup(" more")
                }
                page.markup("</td><td>")
                page.text(item.submitter.account.description)
                page.markup("</td><td>")
                page.text(item.submitter.agent.text)
                page.markup("</td><td>")
                page.markup(Self.words(for: item.status))
                page.markup("</td></tr>")
            }
            page.markup("</table>")
        }

        let ended = submissions?.ended(in: Set(member.accounts), limit: Self.endedLimit) ?? []
        page.markup("<h2>What became of others</h2>")
        if ended.isEmpty {
            page.markup("<p>Nothing yet. This list is kept in memory: after a restart it has only messages that were sent, or may have been.</p>")
        } else {
            page.markup("<table><tr><th>Submitted</th><th>Account</th><th>Agent</th><th>Result</th></tr>")
            for entry in ended {
                page.markup("<tr><td>")
                page.text(MessageHeader.time(entry.submitted) ?? "")
                page.markup("</td><td>")
                page.text(entry.account.description)
                page.markup("</td><td>")
                page.text(entry.agent.name)
                page.markup("</td><td>")
                page.markup(Self.words(for: entry.state))
                page.markup("</td></tr>")
            }
            page.markup("</table>")
        }

        page.markup("<h2>Your accounts</h2>")
        list(member.accounts.map(\.description), in: &page)
        page.markup("<h2>Your agents</h2>")
        if member.agents.isEmpty { page.markup("<p>None.</p>") } else {
            page.markup("<table><tr><th>Agent</th><th>Roles</th><th>Tokens that work</th></tr>")
            for agent in member.agents {
                page.markup("<tr><td>")
                page.text(agent.name)
                page.markup("</td><td>")
                for (index, role) in agent.roles.enumerated() {
                    if index > 0 { page.markup("<br>") }
                    page.text(role.name)
                    page.markup(" for ")
                    page.text(role.account.description)
                }
                page.markup("</td><td>")
                page.number(agent.tokens.count)
                page.markup("</td></tr>")
            }
            page.markup("</table>")
        }
        return page.response()
    }

    private func list(_ names: [String], in page: inout HTMLPage) {
        guard !names.isEmpty else { return page.markup("<p>None.</p>") }
        page.markup("<ul>")
        for name in names {
            page.markup("<li>")
            page.text(name)
            page.markup("</li>")
        }
        page.markup("</ul>")
    }

    /// Everything that ``MessagePreview`` has, from the bytes that would be sent.
    private func message(_ item: MessageOutbox.Item) -> HTTPResponse {
        let preview = item.preview
        var page = HTMLPage(title: "Message")
        page.markup("<p><a href=\"")
        page.path(home)
        page.markup("\">Back</a></p><p>The agent ")
        page.text(item.submitter.agent.text)
        page.markup(" wrote this for the account ")
        page.text(item.submitter.account.description)
        page.markup(". ")
        page.markup(Self.words(for: item.status))
        page.markup(".</p>")
        for warning in preview.warnings { show(warning, in: &page) }

        page.markup("<table>")
        func row(_ name: StaticString, _ addresses: [(String?, String)]) {
            guard !addresses.isEmpty else { return }
            page.markup("<tr><th>")
            page.markup(name)
            page.markup("</th><td>")
            for (index, (name, address)) in addresses.enumerated() {
                if index > 0 { page.markup("<br>") }
                // The address first and by itself: the agent chose the name.
                page.markup("<strong>")
                page.text(address)
                page.markup("</strong>")
                if let name, !name.isEmpty {
                    page.markup(", called ")
                    page.text(name)
                }
            }
            page.markup("</td></tr>")
        }
        row("From", [(preview.from.name, preview.from.address.description)])
        row("To", preview.to.map { ($0.name, $0.address.description) })
        row("Cc", preview.cc.map { ($0.name, $0.address.description) })
        row("Bcc, not seen by the others", preview.bcc.map { (nil, $0.description) })
        page.markup("<tr><th>Subject</th><td>")
        if preview.subject.isEmpty { page.markup("(none)") } else { page.text(preview.subject) }
        page.markup("</td></tr><tr><th>Attachments</th><td>")
        if preview.attachments.isEmpty { page.markup("None") }
        for (index, attachment) in preview.attachments.enumerated() {
            if index > 0 { page.markup("<br>") }
            page.text(attachment.name)
            page.markup(", ")
            page.text(attachment.type)
            page.markup(", ")
            page.number(attachment.byteCount)
            page.markup(" bytes")
        }
        page.markup("</td></tr></table><h2>Text</h2>")
        let isWhole = preview.text.utf8.count <= Self.textLimit
        if isWhole { page.lines(preview.text) } else {
            page.markup("<p class=\"warning\">This text is too long to show all of it. This is only its beginning.</p>")
            page.lines(String(decoding: preview.text.utf8.prefix(Self.textLimit), as: UTF8.self))
        }
        page.markup("<p>End of the message. Its hash is ")
        page.path(SHA256.hex(item.digest.words))
        page.markup(".</p>")
        return page.response()
    }

    private func show(_ warning: MessagePreview.Warning, in page: inout HTMLPage) {
        page.markup("<p class=\"warning\">Warning: ")
        func addresses(_ addresses: [EmailAddress]) {
            for (index, address) in addresses.enumerated() {
                if index > 0 { page.markup(", ") }
                page.text(address.description)
            }
        }
        switch warning {
        case .answersGoTo(let people):
            page.markup("answers to this message don't go to its sender but to ")
            addresses(people)
        case .replyGoesTo(let people):
            page.markup("this is a reply, but these recipients didn't write the message that it answers: ")
            addresses(people)
        case .replyIsUncertain:
            page.markup("this is a reply, but who wrote the message that it answers couldn't be read for certain")
        case .hiddenCharacters:
            page.markup("the text has characters that can't be seen, or that change the order of what is seen. They are marked below")
        }
        page.markup(".</p>")
    }

    // MARK: Words

    static func words(for status: MessageOutbox.Status) -> StaticString {
        switch status {
        case .waitingForApproval: "Waits for your approval"
        case .ready: "Will be sent as soon as the mail server can be reached"
        case .sending: "Is being sent"
        }
    }

    static func words(for state: SubmissionState) -> StaticString {
        switch state {
        case .waitingForApproval: "Waits for your approval"
        case .ready, .sending: "Is being sent"
        case .sent: "Sent"
        case .notSent: "Not sent"
        case .unknown: "May have been sent"
        case .expired: "Waited too long and wasn't sent"
        case .cancelled: "Taken back by the agent"
        }
    }

    // MARK: Other answers

    static func problem(_ status: HTTPStatus, _ text: StaticString) -> HTTPResponse {
        var page = HTMLPage(title: "PhotonMail")
        page.markup("<p>")
        page.markup(text)
        page.markup("</p>")
        return page.response(status)
    }

    static var notFound: HTTPResponse { problem(.notFound, "There is no such page, or no longer.") }

    static func wrongMethod(_ allowed: StaticString) -> HTTPResponse {
        var response = problem(.methodNotAllowed, "This page can't be used that way.")
        response.headers.append(.allow, allowed)
        return response
    }
}
