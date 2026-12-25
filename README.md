# PhotonMail

![PhotonMail: a self-hosted mail gateway that gives AI agents limited, audited access to a mailbox](docs/images/banner.png)

An email service for AI agents, written in Swift. It runs as middleware in
[PhotonHTTP](https://github.com/brennanMKE/PhotonHTTP). PhotonMail holds the mail account's
credentials and connects to the provider over IMAP and SMTP. Each agent gets its own token with
a scoped role, so it can do its job without ever having the password.

**Status: early development.** It has never been connected to a real mail account or identity provider. The design and milestones are in
[docs/PLAN.md](docs/PLAN.md), and the work in progress in [issues/](issues/Issues.md).

PhotonMail is a client of your existing mail provider, not a mail server: it doesn't receive
mail for a domain or relay mail for other programs.

## Goals

- **Scoped roles.** A role says which folders an agent can see and which actions it can take:
  read, label, move, draft or send. Anything not granted is refused, in code.
- **You approve what is sent.** Agents write drafts. By default nothing leaves until you approve
  that exact message; editing it afterwards cancels the approval.
- **Hard limits on sending.** Limits count recipients, not messages, and survive a restart. A
  confused agent can't email 100,000 inboxes.
- **Everything is audited.** Every agent request is recorded, including refused ones.
- **Efficient.** The same approach as [PhotonHTTP](https://github.com/brennanMKE/PhotonHTTP):
  Swift 6, no package dependencies besides PhotonHTTP, value-type protocol state machines, bytes parsed in place,
  bounded memory and no polling where the server can push.

## Example roles

| Role | Can | Can't |
|---|---|---|
| Triage | See Inbox headers, apply labels | Read bodies, draft, send |
| Support | Read one folder, draft replies in its threads | Start new threads, send without approval |
| Receipts | Read mail from listed senders, save attachments | See any other mail |
| Notifier | Send to one fixed address, a few times a day | Read any mail |

## Trying it

```bash
swift run photonmail serve --port 8025     # prints "token for this run: pmail_…"
```

In another terminal:

```bash
auth="Authorization: Bearer pmail_…"        # the token it printed
mail=http://localhost:8025/mail/accounts/demo
curl -N -H "$auth" $mail/events &
curl -H "$auth" --json '{"folder": "INBOX"}' $mail/commands/search_messages
```

Every request needs the token. `serve --port` makes a new one each time it starts and stores it nowhere.

The account `demo` has a few invented messages, and no real mail. Agents can use
REST, as here, or MCP: see [docs/API.md](docs/API.md). Tried out like this, PhotonMail answers programs on this machine only. Don't put it behind a reverse proxy, which would make every request
look local.

`photonmail check` explains a configuration in words, and `photonmail serve --config` uses it: with the tokens of
your agents and, for other machines, over HTTPS. `photonmail token` makes a token, and `photonmail create-ledger` the count that limits sending. Changed tokens and roles are used without a restart. `photonmail set-password`
stores the password of a mail account: see [docs/PASSWORDS.md](docs/PASSWORDS.md). The configuration is described in
[docs/CONFIGURATION.md](docs/CONFIGURATION.md). To see and approve what agents want to send, sign in with a browser and an identity provider of
your own: see [docs/SIGNING-IN.md](docs/SIGNING-IN.md).

## Installing it

[docs/INSTALL-MACOS.md](docs/INSTALL-MACOS.md) sets PhotonMail up on a Mac as a service with a system user of its own, so that agents can't
read the passwords. Nobody has done that on a real Mac yet.

## Platforms

macOS 15 or later. Building needs Swift 6.4.2 or later, such as in Xcode 27.2. The tests also pass on Linux, but no mailbox can be connected from there yet: see [docs/LINUX.md](docs/LINUX.md).

## Releasing

Nothing is released yet. The steps are in [docs/RELEASING.md](docs/RELEASING.md).

## License

MIT. See [LICENSE](LICENSE).
