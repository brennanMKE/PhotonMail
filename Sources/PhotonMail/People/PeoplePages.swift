import HTTPCore
import MailCore
import OpenIDConnect
import Outbox
import Policy

/// The pages that somebody sees after signing in. All of them show only what belongs to this person, also to the owner of the
/// server.
///
/// They only read what is in memory, and wait for no mail work and no disk. What a person decides goes into the queue of
/// ``OwnerDecisions``, and the page that follows shows what came of it.
struct PeoplePages: HTTPHandler {
    /// The most bytes of a message's text on a page.
    static let textLimit = 256 * 1024
    /// The most messages in the list of those that ended.
    static let endedLimit = 100

    let home: String
    let people: PeopleAccess
    let submissions: Submissions?
    let signIn: SignIn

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
        if parts == ["continue"] {
            guard request.method == .post else { return Self.wrongMethod("POST") }
            return await askToContinue(try await Self.field("mark", of: request), member, session)
        }
        guard parts.count == 2 || (parts.count == 3 && ["approve", "reject"].contains(parts[2])), parts[0] == "messages" else {
            return Self.notFound
        }
        guard request.method == (parts.count == 2 ? .get : .post) else { return Self.wrongMethod(parts.count == 2 ? "GET" : "POST") }
        let item = item(parts[1], of: member)
        guard parts.count == 3 else {
            let answer = people.decisions?.answer(for: String(parts[1]), to: member.person.id)
            return if let item { message(item, answer) } else if let answer { gone(answer) } else { Self.notFound }
        }
        guard let item, let decisions = people.decisions else { return Self.notFound }
        guard parts[2] == "approve" else {
            // It can be held back once, and that was tried.
            guard item.status != .sending || decisions.answer(for: item.id.description, to: member.person.id) != .beingSent else {
                return .redirect(home + "/messages/\(item.id)")
            }
            guard decisions.add(.reject(item.id, by: member.person.id)) else { return Self.tooBusy }
            return .redirect(home + "/messages/\(item.id)")
        }
        return await askToApprove(item, try await Self.field("digest", of: request), member, session, decisions)
    }

    // MARK: Decisions

    /// Somebody saw the message with this hash, and is sent to sign in for exactly that.
    private func askToApprove(
        _ item: MessageOutbox.Item, _ shown: String?, _ member: Member, _ session: Session, _ decisions: OwnerDecisions
    ) async -> HTTPResponse {
        guard item.status == .waitingForApproval, shown == SHA256.hex(item.digest.words), Self.isShownWhole(item) else {
            return Self.problem(.conflict, "This message can't be approved, or isn't the one that you saw. Nothing was approved.")
        }
        return await sendToProvider(
            for: .approve(message: item.id.description, digest: item.digest.words), member, session, decisions, returnTo: home + "/messages/\(item.id)")
    }

    private func askToContinue(_ mark: String?, _ member: Member, _ session: Session) async -> HTTPResponse {
        guard member.person.isOwner, let decisions = people.decisions else { return Self.notFound }
        guard let mark, case .stopped(_, mark) = decisions.sendingState else {
            return Self.problem(.conflict, "Sending isn't stopped any more, or was stopped again. Nothing was changed. Please look again.")
        }
        return await sendToProvider(for: .continueSending(mark: mark), member, session, decisions, returnTo: home)
    }

    /// Only if nothing else is open for this person, and wasn't a short time ago.
    private func sendToProvider(
        for action: OwnerAction, _ member: Member, _ session: Session, _ decisions: OwnerDecisions, returnTo path: String
    ) async -> HTTPResponse {
        let time = people.now()
        let mark: String
        switch decisions.ask(for: action, by: member, at: time) {
        case .open(let new): mark = new
        case .overlap: return overlap(path, secondsLeft: PeopleDirectory.questionLifetime)
        case .paused(let seconds): return overlap(path, secondsLeft: seconds)
        }
        let response = await FreshSignIn.ask(for: action, mark: mark, at: time, with: signIn, in: session, returnTo: path)
        if response.status != .seeOther { decisions.withdraw(mark, for: action, by: member) }
        return Self.leave(response)
    }

    private func overlap(_ path: String, secondsLeft: Int64) -> HTTPResponse {
        var page = HTMLPage(title: "Another approval was open")
        page.markup("""
            <p class="warning">Two approvals were open at the same time. Both are cancelled, and nothing was approved. Close every page of your identity \
            provider that is still open.</p><p><strong>If you didn't start both, somebody else may be using your session.</strong> Don't sign in on any page \
            that is open. Sign out here, and tell the owner of this server. <form method="post" action="
            """)
        page.path(home, "/sign-out")
        page.markup("\"><button>Sign out</button></form></p><p>If it was you, wait. Minutes until you can approve something again: ")
        page.number(Int((secondsLeft + 59) / 60))
        page.markup(". Then <a href=\"")
        page.path(path)
        page.markup("\">go back</a> and press the button again. You can turn messages down in the meantime.</p>")
        return page.response(.conflict)
    }

    /// A page that leads to the provider, instead of a redirect: our own policy lets forms go only to this site, and some browsers
    /// apply that to the redirect after a form too.
    private static func leave(_ response: HTTPResponse) -> HTTPResponse {
        guard response.status == .seeOther, let location = response.headers.firstValueString(for: .location),
              let cookie = response.headers.firstValueString(for: .setCookie)
        else { return response }
        var page = HTMLPage(title: "Sign in again", next: location)
        page.markup("<p>Your identity provider will ask you to sign in again. <a href=\"")
        page.address(location)
        page.markup("\">Go there now</a></p>")
        var left = page.response()
        left.headers.append(.setCookie, string: cookie)
        return left
    }

    /// Somebody comes back from the provider with a fresh sign-in. Whether it counts is decided later. The page that follows has no code
    /// of the provider in its address.
    static func cameBack(_ fresh: FreshSignIn, home: String, _ decisions: OwnerDecisions?) -> HTTPResponse {
        guard let decisions, decisions.add(.signedIn(fresh)) else { return tooBusy }
        return switch fresh.action {
        case .approve(let message, _): .redirect(home + "/messages/" + message)
        case .continueSending: .redirect(home)
        }
    }

    /// The only field of a form of ours. `nil` if there is anything else.
    private static func field(_ name: String, of request: HTTPRequest) async throws -> String? {
        let body = try await request.body.collect(upTo: 256)
        let parts = body.readableView.string(in: body).split(separator: "=", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0] == name else { return nil }
        return parts[1].utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) } ? String(parts[1]) : nil
    }

    private static func isShownWhole(_ item: MessageOutbox.Item) -> Bool { item.preview.text.utf8.count <= textLimit }

    // MARK: What belongs to a person

    private func items(of member: Member) -> [MessageOutbox.Item] {
        (people.outbox?.items() ?? []).filter { member.accounts.contains($0.submitter.account) }.sorted { $0.timeLeft < $1.timeLeft }
    }

    /// `nil` also for a message of somebody else, so nobody learns that there is one.
    private func item(_ id: Substring, of member: Member) -> MessageOutbox.Item? { items(of: member).first { $0.id.description == id } }

    // MARK: Pages

    private func overview(for member: Member) -> HTTPResponse {
        let decisions = member.person.isOwner ? people.decisions : nil
        let (sending, answer) = (decisions?.sendingState, decisions?.answerForSending(to: member.person.id))
        var page = HTMLPage(title: "Your mail", refresh: decisions != nil && (sending == nil || answer == .beingChecked))
        page.markup("<p>Signed in as ")
        page.text(member.person.name)
        page.markup(". <form method=\"post\" action=\"")
        page.path(home, "/sign-out")
        page.markup("\"><button>Sign out</button></form></p>")

        if decisions != nil { show(sending, answer, in: &page) }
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

    /// Whether anything is sent at all. Only for the owner of the server.
    private func show(_ sending: OwnerDecisions.SendingState?, _ answer: OwnerDecisions.Answer?, in page: inout HTMLPage) {
        page.markup("<h2>Sending</h2>")
        // What is known about sending may be from before the decision.
        guard answer != .beingChecked else { return page.markup("<p>Your decision is being checked.</p>") }
        if case .refused(let reason) = answer { warn(reason, in: &page) }
        switch sending {
        case nil: page.markup("<p>One moment.</p>")
        case .works: page.markup("<p>Mail can be sent.</p>")
        case .unavailable: page.markup("<p class=\"warning\">Nothing can be sent. The output of PhotonMail says why.</p>")
        case .stopped(let isByLimits, let mark):
            page.markup("<p class=\"warning\">")
            page.markup(isByLimits ? "Nothing is sent, because agents went over their limits again and again." : "Nothing is sent. It was stopped.")
            page.markup(" The audit log shows what agents tried.</p><form method=\"post\" action=\"")
            page.path(home, "/continue")
            page.markup("\"><input type=\"hidden\" name=\"mark\" value=\"")
            page.path(mark)
            page.markup("\"><button>Sign in to send again</button></form>")
        }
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
    private func message(_ item: MessageOutbox.Item, _ answer: OwnerDecisions.Answer?) -> HTTPResponse {
        let preview = item.preview
        let isWaiting = item.status == .waitingForApproval
        var page = HTMLPage(title: "Message", refresh: answer == .beingChecked || !isWaiting)
        page.markup("<p><a href=\"")
        page.path(home)
        page.markup("\">Back</a></p><p>The agent ")
        page.text(item.submitter.agent.text)
        page.markup(" wrote this for the account ")
        page.text(item.submitter.account.description)
        page.markup(". ")
        page.markup(Self.words(for: item.status))
        page.markup(".</p>")
        if isWaiting, case .refused(let reason) = answer { warn(reason, in: &page) }
        if answer == .beingChecked { page.markup("<p>Your decision is being checked.</p>") }
        if answer == .beingSent { page.markup(Self.wasOnItsWay) }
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
        let isWhole = Self.isShownWhole(item)
        if isWhole { page.lines(preview.text) } else {
            page.markup("<p class=\"warning\">This text is too long to show all of it. This is only its beginning.</p>")
            page.lines(String(decoding: preview.text.utf8.prefix(Self.textLimit), as: UTF8.self))
        }
        page.markup("<p>End of the message. Its hash is ")
        page.path(SHA256.hex(item.digest.words))
        page.markup(".</p>")
        // After everything that they agree to.
        guard people.decisions != nil, answer != .beingChecked, item.status != .sending else { return page.response() }
        if isWaiting {
            if isWhole {
                page.markup("<p>To approve exactly this message, sign in again. It is then sent once, soon.</p><form method=\"post\" action=\"")
                page.path(home, "/messages/", item.id.description, "/approve")
                page.markup("\"><input type=\"hidden\" name=\"digest\" value=\"")
                page.path(SHA256.hex(item.digest.words))
                page.markup("\"><button>Sign in to approve</button></form>")
            } else {
                page.markup("<p class=\"warning\">It can't be approved, because nobody can see all of it here.</p>")
            }
        }
        page.markup("<form method=\"post\" action=\"")
        page.path(home, "/messages/", item.id.description, "/reject")
        page.markup("\"><button>Turn down</button></form>")
        return page.response()
    }

    /// What this person decided about a message that isn't here any more.
    private func gone(_ answer: OwnerDecisions.Answer) -> HTTPResponse {
        var page = HTMLPage(title: "Message", refresh: answer == .beingChecked)
        switch answer {
        case .beingChecked: page.markup("<p>Your decision is being checked.</p>")
        case .done: page.markup("<p>You approved this message. It isn't here any more: the list says what became of it.</p>")
        case .turnedDown: page.markup("<p>You turned this message down.</p>")
        case .beingSent: page.markup(Self.wasOnItsWay)
        case .refused(let reason): warn(reason, in: &page)
        }
        page.markup("<p><a href=\"")
        page.path(home)
        page.markup("\">Back</a></p>")
        return page.response()
    }

    private func warn(_ reason: OwnerDecisions.Reason, in page: inout HTMLPage) {
        page.markup("<p class=\"warning\">")
        page.markup(Self.words(for: reason))
        page.markup("</p>")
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

    static func words(for reason: OwnerDecisions.Reason) -> StaticString {
        switch reason {
        case .notWaiting: "Nothing was approved. This message doesn't wait for you any more."
        case .cancelled: "Nothing was approved. This sign-in was cancelled, took too long, or you asked again after it. Please press the button again."
        case .tooOld:
            "Nothing was approved. Your identity provider didn't ask you to sign in again, or its clock is behind PhotonMail's."
        case .clock: "Nothing was approved. Your identity provider's clock is ahead of PhotonMail's."
        case .tooMany: "Nothing was approved. Too many sign-ins were used in the last day. Those from a day ago stop counting."
        case .used: "Nothing was approved. This sign-in was used before. Please try again."
        case .noFile: "Nothing was approved, because PhotonMail couldn't write down that you signed in. Its output says why."
        case .noRecord: "Nothing was approved, because the audit log can't be written. The output of PhotonMail says why."
        case .notStopped: "Nothing was changed. Sending wasn't stopped any more, or was stopped again."
        case .ledger: "Sending is still stopped, because the count of recipients can't be read or written."
        }
    }

    static let wasOnItsWay: StaticString =
        "<p class=\"warning\">This message was on its way already when you turned it down, so it may have been sent. The list says what became of it.</p>"

    // MARK: Other answers

    static var tooBusy: HTTPResponse { problem(.serviceUnavailable, "PhotonMail is busy. Nothing was decided. Please try again in a moment.") }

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
