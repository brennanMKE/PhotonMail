# Trust between agents and the service

Options for #0010, prepared 2026-12-23. **Decided by the owner on 2026-12-23: option B,** a system user of its own,
but people approve with a fresh sign-in at an identity provider instead of `sudo` ([PLAN.md](PLAN.md) section 10).
The rest of this paper is the reasoning from before.

**Changed on 2026-12-23.** The owner decided that agents connect over HTTPS, from a company network or
homelab ([PLAN.md](PLAN.md) section 10). This paper assumed agents on the same machine and a Unix
socket. What it says about files, users and approval still holds when an agent runs on PhotonMail's
machine.

**Since #0054** people sign in with a browser ([SIGNING-IN.md](SIGNING-IN.md)). What that adds for an agent with a shell on the owner's
machine: it can open the same pages, but it has no session. If it can read the browser's cookies, it can see what the owner sees and
turn messages down, for up to 8 hours. To approve it needs a sign-in at the provider at that moment. **It may still get one:**

- **From the owner, by swapping the page.** With the copied session it asks to approve a message of its own, and opens the provider's page for that in
  the owner's browser. The provider doesn't show the message. Two things make that harder:
  - An answer of the provider counts once, in the first browser that brings it, also if it fails there. An agent gets around that if it is
    first, or keeps the answer from arriving, such as by changing the address so that the provider answers in another way (`response_mode`).
  - Each person has one open question. If the agent asks while the owner's is open, or the other way round, both are cancelled, the one who asked last
    sees why, and `serve` says so. For 10 minutes after that, this person can't ask for anything that needs a sign-in. By then every page of the
    provider from before has expired. So it doesn't help the agent to ask a second time while the owner is still at the provider.

  **What is left:**
  - If the owner has no question open and signs in on a page that the agent opened, that approves the agent's message.
    The same goes for an owner who stays at the provider's page for more than 10 minutes, or while PhotonMail is started again: their question is over then.
  - **The price: with a copied session the agent can keep the owner from approving, and from turning sending on, for as long as the session works,** up to
    8 hours. Nothing goes out through that, and turning messages down always works.

  So sign in only right after pressing the button yourself, and only on the page that this opened. That needs a browser that shows it: an agent that
  controls the browser can fake even that.
- **By itself,** if it can sign in there: with a saved password, or a passkey that asks for nothing.

So keep the browser out of the agent's reach: another user, or another device such as a phone. If PhotonMail runs as the owner's own
user, the agent can read its files, and none of this helps.

**Question.** Which user and process hold the mail password, and how does PhotonMail tell the owner
from an agent running as the owner?

**Recommendation: option B.** Run `photonmail` as its own system user. Agents reach it through a Unix
socket. The owner proves who they are with `sudo`: the kernel then reports user 0 on the socket, and an
agent can't get there without the password or a fingerprint. This needs no signed build and works the
same on Linux. Before M5, decide whether to add a signed app that shows each message with Touch ID.

**Main cost.** Installing and updating need `sudo`, and the `sudo` prompt doesn't show the message
being approved.

**The plan's suggestion doesn't work as written.** A service running as another user can't show Touch ID
itself; a program in the owner's login session has to. Nor can it use the modern Keychain later.

Marks: **[D]** documented, **[J]** our judgement, **[T]** test on a real machine before relying on it.

## The options

- **A. Same user.** A login agent running as the owner, password in a file. MailBroker is close to
  this, with its password in the Keychain. Touch ID works directly.
- **B. Service user.** A launchd daemon or systemd service with its own user. All its files are private
  to that user. The program is in a folder only root can write.
- **C. Same user, signed.** As A, but the password is in the Keychain, tied to our code signature.

## What an agent with a shell can do

The agent runs as the owner, without a sandbox. All cells are [J] unless marked.

| Asset | A. Same user | B. Service user | C. Same user, signed |
|---|---|---|---|
| Credentials | Read the file and log in to the provider | Can't read them | Can't read them silently [D1], but can point the config at its own server and be sent the password, unless the server name is stored with it |
| Roles and config | Rewrite them | Can't | Rewrite them, unless we seal them with a Keychain key |
| Agent tokens | Use any token the owner's user can read | **The same** | The same |
| Ledger | Edit, delete or restore an old copy | Can't | Can't forge it if sealed; can still delete it or restore an old copy |
| Stop switch | Turn it off, or restart the service | Can't turn it off | As the ledger |
| Audit log | Edit or delete | Can't | Delete |
| Approval | Go around it with the password | Ask for a prompt, but not answer it | Ask for a prompt, but not answer it |

**Tokens don't separate agents that share a user.** Each can read the others' tokens, so it really has
all their roles [J]. A hard line between agents needs separate users, containers or virtual machines.

## Telling the owner from an agent

A user ID check can't do it when both run as the owner. The owner has to do something an agent can't.

| Proof | Works with | Limits |
|---|---|---|
| `sudo photonmail approve` | B, on macOS and Linux, unsigned | Generic prompt. Useless if `sudo` needs no password |
| Touch ID shown by the service | A and C only | A daemon can't show it |
| Signed app in the owner's session, with a Secure Enclave key that needs Touch ID for each signature | B, macOS | Needs Developer ID signing and a provisioning profile |
| polkit prompt | B, Linux desktop | Needs an authentication agent in the session [D9] |

### Can a service user show Touch ID to the owner? No.

- launchd applies `UserName` only to services in the system domain, and `LimitLoadToSessionType` only
  to agents [D2]. So a process with its own user is a daemon, outside the owner's session.
- Apple says a daemon shouldn't connect to the window server, and to use an agent instead [D3].
- Apple's support engineers say Touch ID is supported only "from a standard app context" [D4]. In
  another thread they say Local Authentication is for a login session, not for daemons, and that an
  `LAContext` can't be passed to a daemon. We saw that one only as a search excerpt [D5].
- MailBroker calls it from a login agent. That is outside the strict wording of [D4], so treat it as
  working in practice, not as promised.

**So a helper must run in the owner's session, and its word isn't enough.** An agent runs as the same
user and could connect and say "approved". The service needs one of these:

1. **A signature.** The helper holds a Secure Enclave key that needs Touch ID or the password for each
   use [D6]. It signs the hash of the message and recipients with a one-time number from the service.
2. **A check of the helper's code signature.** This needs signed builds. The process ID in
   `PeerCredentials` isn't enough, because IDs are reused.

The signature alone has a gap: any program that can load the key could show a prompt with its own
wording. Keeping the key in the data protection Keychain limits it to our signed app, which also makes
the wording trustworthy [J][T]. That is why the app needs real signing.

### Why `sudo` first

The system already provides it, and `/etc/pam.d/sudo_local.template` on this Mac has a line that turns
on Touch ID for it [D]. The approve command runs as root from a folder agents can't write, and shows
the message itself. Rejecting and stopping need no proof, because they are the safe direction.
`sudo` remembers a password for 5 minutes per terminal by default [D7], so the installer should set
`timestamp_timeout=0` for this command [T].

## Credentials

- **B:** a file with mode 0600 owned by the service user. The data protection Keychain "is only
  available in a user login context" and not from a daemon [D1]. A daemon could use the System keychain,
  which adds little over the file [J]. So "then the Keychain" in decision 2 fits C, not B.
- **C:** the data protection Keychain needs entitlements approved by a provisioning profile, and a
  command-line tool has to be wrapped in an app-like bundle to carry one [D1]. The older file-based
  Keychain uses access lists; there an ad-hoc signature changes with each build and prompts again.
- **Linux, B:** `LoadCredentialEncrypted=` keeps the file encrypted on disk, with the TPM if there is
  one, and only the service's user and root can read it [D8]. Linux has no equal of C [J].

## Which program hosts it, and how agents connect

`photonmail`, in its own process, under every option. In a shared process, a flaw in a public site
could read the password from memory. Other servers can still add the middleware, and the documentation
should say what they give up. Agents run `photonmail mcp`, which forwards to the Unix socket. HTTP on
loopback stays off by default, because it can't report the caller's user.

## Unsigned development builds

- **Can protect:** everything in B except the signed app. File ownership doesn't depend on signing.
- **Can't protect:** anything under A or C. The Keychain has no stable signature to trust, the service
  can't tell which program is calling, and a debug build's memory may be readable by other programs of
  the same user [J]. Use only scripted servers in a build run as your own user.

## Honest limits of B

An agent with a shell as the owner can still:

- **Reach the mail another way:** a browser signed in to webmail, Apple Mail's data, or a saved
  password. PhotonMail can't close these.
- **Use every role** whose token it can read, within that role's limits.
- **Trick the owner:** start `sudo` and hope for a stray fingerprint, or change the shell's settings so
  that `sudo` runs a fake that captures the password. Rule: approve only what you just typed, in a
  terminal no agent uses.
- **Control the screen,** if it has computer use or Accessibility access.

B is no better than A if `sudo` needs no password, if the agent has root another way (such as Docker on
Linux), or if the program is somewhere agents can write. **On this Mac `/opt/homebrew/bin` belongs to
`brennan`, so a Homebrew install would undo B.** `/usr/local/bin` belongs to root.

## The simplest option for one person on one Mac

**A, plus a sandbox around each agent.** No `sudo`, no signing, and Touch ID prompts that show the
message. It is quick, and MailBroker shows how. The protection is then the agent's sandbox, not
PhotonMail. Claude Code's documentation says its Bash sandboxing "isn't a security boundary" and
doesn't cover its Read tool, hooks or MCP servers [D10]. If you choose A, the README must say that
roles guard against mistakes, not against an agent that looks for the password.

B costs one install script more than A. The password opens a whole mailbox, so B is still recommended.

## What changes in the plan

| Milestone | Change under B |
|---|---|
| M0 | #0015: the socket's folder can't be 0700, or agents can't enter. Use a folder only the service can write, and a list of allowed user IDs. Clients check the server's user ID too |
| M2 | Service user, install script and `sudo photonmail account add` come before the first stored password. Now they are in M6 |
| M3 | Tokens are created with `sudo`. Owner commands require user 0 on a separate socket |
| M5 | Approve with `sudo`, or with the signed app if chosen |
| M6 | Installer package; no plain Homebrew formula |

Under A or C: a login agent, and Touch ID from the service. C also needs signing before M2.

## To test first

1. `sudo` with Touch ID in the terminals you use, including over SSH, where a password is likely needed.
2. `timestamp_timeout=0` set for one command only, in two commands from one terminal.
3. A daemon's Touch ID call fails as expected, and doesn't hang.
4. For the signed app: a Secure Enclave key that asks each time, and is refused to an unsigned program.

## Sources

- D1 [TN3137, On Mac keychains](https://developer.apple.com/documentation/technotes/tn3137-on-mac-keychains) and [Signing a daemon with a restricted entitlement](https://developer.apple.com/documentation/xcode/signing-a-daemon-with-a-restricted-entitlement)
- D2 `man 5 launchd.plist` and D7 `man 5 sudoers`, both on macOS 27
- D3 [TN2083, Daemons and Agents](https://developer.apple.com/library/archive/technotes/tn2083/_index.html) (old, no longer updated)
- D4 [Apple forum 672162](https://developer.apple.com/forums/thread/672162), 2021. D5 [Apple forum 106386](https://developer.apple.com/forums/thread/106386)
- D6 [Protecting keys with the Secure Enclave](https://developer.apple.com/documentation/security/protecting-keys-with-the-secure-enclave)
- D8 [systemd credentials](https://systemd.io/CREDENTIALS/), D9 [polkit](https://polkit.pages.freedesktop.org/polkit/polkit.8.html), D10 [Claude Code sandboxing](https://code.claude.com/docs/en/sandboxing)
