import Auth
import HTTPCore
package import OpenIDConnect
import Outbox

/// What the pages for people need, besides the mail system.
package struct PeopleSetup: Sendable {
    let configuration: MailConfiguration
    let signIn: MailConfiguration.SignInSettings
    let secrets: SignInFile.Secrets
    let file: SignInFile
    /// How the identity providers are asked. Only tests have another one.
    let transport: any ProviderTransport
    let report: @Sendable (String) -> Void
}

/// What a reload of the configuration changes about people.
struct PeopleAccess: Sendable {
    let directory: PeopleDirectory
    let desk: PeopleDesk
    /// Both are `nil` if nothing can be sent.
    let outbox: MessageOutbox?
    let decisions: OwnerDecisions?
    let now: @Sendable () -> Int64
}

/// The part of PhotonMail for people with a browser: everything below `/mail/people`.
///
/// - It never looks at an agent's token, and refuses every request that has an `Authorization`. The part for agents never
///   looks at a cookie. So neither opens the other.
/// - `SignIn` of PhotonHTTP decides who is there, and refuses forms from other sites. Only the pages for signing in work
///   without a session.
struct PeopleSite: Sendable {
    private let access: AccessRules
    private let signIn: SignIn
    private let pages: PeoplePages
    /// The path of the first page.
    private let home: String
    /// PhotonMail's address for browsers, and the `Host` that they send with it.
    private let address: String
    private let host: String

    /// - Parameter path: where PhotonMail is.
    init(_ setup: PeopleSetup, below path: String, access: AccessRules, people: PeopleAccess, submissions: Submissions?) throws {
        let (settings, directory, desk) = (setup.signIn, people.directory, people.desk)
        let home = path + PeoplePaths.part
        guard let keys = CookieKeys([setup.secrets.cookieKey]) else { throw SignInFile.Problem(reason: .damaged) }
        let reports = FewReports(now: people.now, setup.report)
        signIn = try SignIn(
            origin: settings.address,
            providers: settings.providers.map { provider in
                try ProviderConfiguration(
                    name: provider.name, issuer: provider.issuer, clientID: provider.clientID, clientSecret: setup.secrets.secret(for: provider))
            },
            // No path is open: a spelling that was forgotten here then needs a session and isn't let through.
            keys: keys, access: .required(), signInPath: home + "/sign-in", signOutPath: home + "/sign-out", cookieSuffix: "mail",
            transport: setup.transport, clock: AuthClock(people.now), accepts: { directory.accepts($0) },
            approved: FreshSignIn.receiver { [decisions = people.decisions] fresh in PeoplePages.cameBack(fresh, home: home, decisions) },
            log: { reports.add($0) },
            admits: { token, _ in
                let id = PersonID(token.identity)
                guard let member = directory.member(id) else {
                    desk.noteStranger(id)
                    return false
                }
                return desk.noteSignIn(of: member)
            })
        pages = PeoplePages(home: home, people: people, submissions: submissions, signIn: signIn)
        self.home = home
        address = settings.address
        host = String(settings.address.dropFirst("https://".count))
        var access = access
        access.origins = [settings.address]
        self.access = access
    }

    func isMine(_ path: String) -> Bool { path == home || path.hasPrefix(home + "/") }

    /// Answers a request whose path ``isMine(_:)``.
    func answer(_ request: HTTPRequest, context: RequestContext) async throws -> HTTPResponse {
        // The same as for agents, but a form of our own pages names their address.
        guard access.allow(request, from: context.connection), !request.headers.contains(.authorization) else {
            return HTTPResponse(status: .forbidden).forPeople()
        }
        let path = request.string(of: request.path)
        // Cookies belong to one name, so signing in works only there.
        guard isAtAddress(request) else {
            return request.method == .get ? .redirect(address + home) : HTTPResponse(status: .forbidden).forPeople()
        }
        // Otherwise the way back leads to `/`, which isn't ours.
        if path == signIn.signInPath, request.method == .get, !request.string(of: request.query).contains("return_to=") {
            return .redirect(path + "?return_to=" + home)
        }
        return try await signIn.handle(request, context: context, next: pages).forPeople()
    }

    private func isAtAddress(_ request: HTTPRequest) -> Bool {
        let named = request.headers.firstValueString(for: .host) ?? request.string(of: request.authority)
        let name = named.lowercased()
        return name == host || name == host + ":443"
    }
}
