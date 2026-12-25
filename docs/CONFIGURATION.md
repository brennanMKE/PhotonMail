# Configuration

One JSON file says which mail accounts there are, which agents, and what each agent may do.
[example-config.json](example-config.json) is a complete example.

```bash
photonmail check photonmail.json
photonmail serve --config photonmail.json
```

`check` explains in words what each role can and can't do, and warns about risky roles. Without a path
it reads `photonmail.json` in the current folder. It never changes anything and connects to nothing. Of the paths
in the file it looks only at `dataFolder`, and there at which accounts have a password.

| Exit status | Meaning |
|---:|---|
| 0 | PhotonMail can use the file. There may be warnings: a risky role can be what you want, so read them |
| 1 | The file has an error, or can't be read safely |
| 2 | The command line is wrong |

## Rules

- **An unclear file is an error.** Unknown keys, repeated keys and names that don't exist are never
  ignored. Each problem is shown with its line, column (in Unicode code points) and keys.
- **Every limit on access must be written**, also when there is none: `"any"` or `"anyone"`. An empty
  list means none or nobody.
- **No secrets.** Passwords and tokens don't belong in this file, only the SHA-256 of a token. A key such as
  `password` is an error, and its value is never shown.
- The file must be an ordinary file, not a symbolic link. It and its folder must belong to the user that runs PhotonMail,
  or to root: then PhotonMail can't change its own configuration. Nobody else may write to them, not even through an access
  control list. Folders above aren't checked.
- It is plain JSON in UTF-8: no comments, no comma after the last value, and whole numbers only. At most
  1 MiB.

## Keys

All but `listen`, `dataFolder`, `people` and `signIn` are required. Write `{}` if there are none of a kind.

| Key | Value |
|---|---|
| `version` | `1` |
| `groups` | People by name. Each group is a list of addresses and domains |
| `accounts` | Mail accounts by name |
| `roles` | Roles by name |
| `agents` | Agents by name |
| `listen` | Where `photonmail serve` answers. Without it, the file can only be checked |
| `dataFolder` | [The folder for PhotonMail's own files](#limits-on-sending). Required if a role may send, and to connect accounts |
| `people` | [Who may sign in with a browser](#people), by name. Without it, nobody can |
| `signIn` | Where and how they sign in |

Names are compared byte for byte, so `Support` and `support` are different. `check` warns about names
that look alike, but doesn't notice letters of different scripts, such as Latin and Cyrillic `a`. Two agents or
accounts whose names differ only in how a letter such as `é` is encoded are an error.

**An address** is `"ann@example.com"`. **A domain** is `{"domain": "example.com", "subdomains": false}`,
which means every address there. With `true` it includes the domains below it. `check` warns if either has other
characters than ASCII, because a copied address can have a letter that only looks like the right one.

**An account** has:

| Key | Value |
|---|---|
| `address` | The sender of its mail |
| `user` | The name to log in with |
| `imap`, `smtp` | `{"server": "imap.example.com", "port": 993}`. TLS from the start is needed, so usually 993 and 465 |
| `recipientsPerDay` | 1 to 500: how many recipients all agents together may send to in a day. Required if a role may send for the account, and there is no default. 100 is a good start |
| `person` | A name from `people`. Required if the file has `people`, and an error without it |

**An agent** has `roles`, a list of names. It can have one role for each account. It also has `tokens`, see
[Tokens](#tokens). Without one that works, it can't connect.

**A role** has:

| Key | Value |
|---|---|
| `account` | The name of one account |
| `actions` | A list of `headers`, `read`, `attachments`, `label`, `move`, `trash`, `draft` and `send`. None includes another; listing and searching need `headers` |
| `folders` | A list of full folder names, or `"any"`. A folder doesn't include those below it |
| `people` | A list of groups, or `"anyone"`. Mail matches if a member is in From, To or Cc |
| `age` | `{"days": 30}`, counted from when the server received the mail, or `"any"` |
| `send` | Required with the action `send`, and an error without it |

**`send`** has:

| Key | Value |
|---|---|
| `recipients` | A list of addresses and domains, or `"anyone"` |
| `approval` | `"always"`: you approve each message. `"never"` needs `recipients` to be a list of addresses, without domains |
| `replyOnly` | `true`: only replies to mail that the role can see, and only to people in that mail |
| `recipientsPerMessage` | 1 to 500, or 10 if it is missing |
| `recipientsPerHour` | 1 to 500, or 20 if it is missing |
| `recipientsPerDay` | 1 to 500, or 50 if it is missing |

### People

[SIGNING-IN.md](SIGNING-IN.md) is the guide. **A person** has:

| Key | Value |
|---|---|
| `issuer` | The address of their identity provider. It must be one of those in `signIn` |
| `subject` | The provider's ID for the person. Not an email address. `serve` says what to write when somebody signs in who isn't in the file |
| `owner` | `true` for exactly one person, who owns the server |
| `revoked` | `true` shuts the person out, with their agents, also while `serve` runs. Their accounts can stay in the file |

**`signIn`** has:

| Key | Value |
|---|---|
| `address` | PhotonMail's address as browsers show it, such as `"https://mail.example.com:8443"`. The name must be in `names` of `listen`, with a certificate, and the port the same. Leave out port 443 |
| `providers` | Identity providers by name, at most 10. Each has an `issuer`, with `https`, and a `clientID`. A client secret is stored with `photonmail set-client-secret <provider>`, never here |

An agent can't have roles for the accounts of two people.

### Limits on sending

**Without `people`, only roles that need no approval can send,** because nobody can [approve a message](SIGNING-IN.md#approving-a-message).

- To, Cc and Bcc count together, for the role, for the account's `recipientsPerDay`, and for the whole service: 500 in a
  day, fixed in the code. The lowest one wins. A message that then can't be sent counts too.
- An hour and a day are the last 60 minutes and the last 24 hours. Time while the machine is off doesn't count, so limits
  may last longer, never shorter.
- **A message over a limit is refused.** It doesn't wait. Too many of them stop all sending.
- **A message that needs your approval** waits at most 24 hours, and is dropped then. After the approval it is sent within
  15 minutes or dropped. A restart drops all of them.

**`dataFolder`** is for files that PhotonMail writes itself: `audit.jsonl`, the record of what agents did, [`passwords`](PASSWORDS.md), [`sign-in`](SIGNING-IN.md#the-file-sign-in), [`approvals`](SIGNING-IN.md#approving-a-message), and `ledger/ledger`, the
[count of recipients](SEND-LEDGER.md). Without the folder no account can be connected, because nothing is done that can't be recorded.

```bash
mkdir -m 700 /var/lib/photonmail
photonmail create-ledger photonmail.json     # once, before the first mail is sent
```

- **`create-ledger` makes the first count, and never replaces one,** not even a damaged one. Only you should run it: a new one knows
  of no mail that was sent, so every limit starts at zero. What to do after damage is in [SEND-LEDGER.md](SEND-LEDGER.md#a-missing-ledger).
- **`serve` never makes one.** If it is missing, damaged or in use, `serve` says so when it starts. Reading works, and nothing is sent
  until you have fixed it and started `serve` again.

- It must be an absolute path, without `~`, `.` or `..`. It doesn't start at the folder of the configuration, because then
  moving that file would mean another folder, without the count. On macOS write `/private/var` instead of `/var`, which is a link:
  [commands with `sudo`](PASSWORDS.md#who-may-run-the-commands) follow none.
- It must be a folder and not a symbolic link, and belong to the user that runs PhotonMail. Nobody else may have any
  access, also not through an access control list. Folders above it aren't checked.
- `check` looks at it and says what is wrong, and `serve` doesn't start with one that it can't use. Neither makes or
  changes it, or anything in it.

**`listen`** has:

| Key | Value |
|---|---|
| `address` | An IP address of this machine, not a name. `"127.0.0.1"` or `"::1"` is for programs on this machine only; `"0.0.0.0"` is every network that the machine is in |
| `port` | 1 to 65535, or 0 for a free one |
| `names` | The names that agents use for this machine. Requests for any other name in `Host`, also `localhost`, get 403. Without `names`, only `localhost` and loopback addresses work |
| `certificate`, `privateKey` | Paths of two PEM files. With them, `serve` answers with HTTPS only. A path that isn't absolute starts at the folder of the configuration |

**If other machines can reach the address,** the certificate, at least one name and at least one token that isn't
revoked are needed. Without them the file is an error, and `serve` stops before it opens a socket. The one exception is
[a file whose last token goes](#changes-while-serve-runs) while `serve` runs.

## Tokens

A token is a secret that only its agent has. The file has its SHA-256, which can't be turned back into it.

```bash
photonmail token
```

This prints a new token, and the entry with its hash to copy into `tokens`. Give the token to the agent now: PhotonMail
writes it to no file and can't show it again. What a terminal has shown may stay in its history, so clear that if
others can see it.

```json
"helper": {
  "roles": ["support"],
  "tokens": [
    {"id": "helper-2", "sha256": "the 64 digits"},
    {"id": "helper-1", "sha256": "the 64 digits", "revoked": true}
  ]
}
```

- **`id`** is your name for the token. An ID and a token can each be in the file only once, in all agents together.
- **Replacing one:** add the new token, give it to the agent, then revoke the old one.
- **Revoking one:** write `"revoked": true`. A running `serve` refuses it about 5 seconds later. **Read what `serve` writes
  to standard error:** if the file has a mistake, the token still works. Leave the entry there, so that its ID
  isn't used again. Taking out a token or its agent has the same effect.
- `serve --config` never prints a token.

### Changes while `serve` runs

`serve` looks at the file every 5 seconds, and uses changed tokens, agents, roles and groups without a restart. It says on
standard error what it did.

- **A file with an error changes nothing,** nor one that can't be read safely, because what it means isn't certain. The
  old tokens and roles stay in use, **also a token that the file revokes.**
- **A restart is needed** for changes to `listen`, `accounts`, `dataFolder` and `signIn`, and if a name in `people` is somebody else now. If a file has any, its new tokens and changed roles aren't
  used. **But every token that isn't valid in it is revoked at once,** because that only takes access away. The same
  holds if its tokens can't be used, for example because one was revoked before. The next good file is used in full.
- **People who are taken out** lose everything at once in the same way: their sessions, their agents' tokens and their waiting
  messages. See [SIGNING-IN.md](SIGNING-IN.md#taking-somebody-out).
- **Putting an old file back** therefore revokes the tokens that were added since, and doesn't bring the revoked ones back.
- What was revoked, what wasn't used, and why, is written once for each change of the file.
- **A revoked token** is refused from then on. Its open streams end, and its commands that haven't started aren't done.
  A change of the mailbox that is already running is finished. A request whose body is still arriving gets 401.
- **It can't come back** until a restart, not even with another ID or for another agent. Of a file that
  tries, only what it revokes counts. The same goes for a file that uses an old ID for a new token.
- **Roles:** old tokens stop first, then roles change, then new tokens work. If an agent has no role for an account any more,
  its streams there end. A command that is already running goes on with the old role. Results that an agent has already
  can be fetched for up to 15 minutes, as long as it has some role for the account.
- **Without a token that works,** nobody gets in, also when other machines can reach the address. `serve` runs on, and
  adding a new token opens it again. But `check` calls such a file an error, and `serve` doesn't start with it.
- 1024 tokens can be used between two starts, with the revoked ones.

## Serving over HTTPS

```bash
photonmail serve --config photonmail.json
```

With `--log <path>` after that, everything it says goes to this file, with the date, and not to the terminal. The file is for a service, such as
[that of the install script](INSTALL-MACOS.md). It has at most 1 MiB. Then it is replaced, and one old file is kept, with `.1` at its end. Its
folder must be as private as the `dataFolder`.

Each account needs a [password](PASSWORDS.md), which `photonmail set-password` stores. `serve` starts without one, and says which accounts
have none. The account `demo` with invented mail exists only without a configuration.

**No real mail server was tried yet:** all of this is tested with invented passwords and servers.

- An account is connected when an agent first needs it, always with TLS and a certificate for the server's name.
- The password is read again for each new connection, before anything is connected.
- **An account that fails doesn't affect the others.** Standard error says which account, which server and why, once until the
  reason changes, and again when it works. It never has the server's own words, because a server could repeat a password.
- Stopping `serve` gives a message on its way 10 seconds to get its result.

Don't put PhotonMail behind a reverse proxy, and not behind `tailscale serve`, which is one too: every request
would seem to come from this machine.

**Restarting can take half a minute.** If agents were connected, the system may keep the port for about 30 seconds
after `serve` stops, and until then a new one ends with "is in use". It could take the port at once, but then macOS would
also let it start beside another program that has the same port at another address, such as `0.0.0.0`, and agents' tokens
could go to that program. If something restarts `serve` by itself, let it wait a few seconds between attempts. Prefer
one address to `0.0.0.0`: PhotonMail can't keep a program that starts later from taking the port at a single address.

### The certificate

- `certificate` has the certificate of this machine first, then those between it and the root, as `fullchain.pem`
  from most tools does. It must be valid now and for every one of the `names`. It must have no private key in it.
- `privateKey` has the key without a password: EC P-256, or RSA with 2048 bits.
- **Nobody else may read the key,** not even its group: use `chmod 600`. So it must belong to the user that runs
  PhotonMail. The certificate may also belong to root. Neither may be a symbolic link. Nobody else may write to them or to their folders.
- The Keychain isn't used.

**Renewal needs no restart.** `serve` looks at both files every minute. New connections use the new certificate, and
open ones go on with the old one. If the new files can't be used, for example because only one of them has been
replaced so far, the old certificate stays in use. The reason is written once to standard error. Don't send SIGHUP:
it ends PhotonMail. A changed configuration needs no signal either.

At its start, `serve` doesn't accept files that it can't use. `check` doesn't open them. The static build for
Linux has no TLS, so there both refuse a configuration with a certificate: see [LINUX.md](LINUX.md).

### With Tailscale

*Written from the documentation of PhotonHTTP and Tailscale. Not tried yet.*

Turn on HTTPS certificates for the tailnet in Tailscale's admin console. The names of machines with a certificate
are then public, in the Certificate Transparency logs. Then, on the machine with PhotonMail:

```bash
mkdir -m 700 tls
tailscale cert --cert-file tls/cert.pem --key-file tls/key.pem box.example-tailnet.ts.net
chmod 600 tls/key.pem
```

```json
"listen": {
  "address": "100.64.0.5",
  "port": 8443,
  "names": ["box.example-tailnet.ts.net"],
  "certificate": "tls/cert.pem",
  "privateKey": "tls/key.pem"
}
```

`address` is the machine's own Tailscale address, which `tailscale ip -4` shows. So only the tailnet can connect,
not the local network. Agents use `https://box.example-tailnet.ts.net:8443/mail/mcp`.

The certificate is valid for 90 days. Run the same two commands again regularly, for example every day: Tailscale
gets a new one only when the old one ends soon.

On Linux, `scripts/linux/tailscale-cert.sh` of PhotonHTTP, version 0.1.1 or later, installs a daily timer for this.
It makes the key readable for its group, which PhotonMail refuses, so change that in its last argument. The folder
belongs to root, which is fine.

```bash
sudo ./tailscale-cert.sh install box.example-tailnet.ts.net /etc/photonmail/tls photonmail:photonmail \
  'chmod 600 /etc/photonmail/tls/key.pem'
```

### With files from elsewhere

Any tool that writes PEM files works, such as an ACME client or your own certificate authority. The agents' machines
must trust the issuer. Many tools keep the files as links, or in a folder that only root can read. Then let the tool
copy them after each renewal, as root, with `install`:

```bash
install -o photonmail -g photonmail -m 600 privkey.pem /etc/photonmail/tls/key.pem
install -o photonmail -g photonmail -m 644 fullchain.pem /etc/photonmail/tls/cert.pem
```

## Warnings

`check` warns about roles that send without approval, to anyone or to a whole domain; that see all mail;
that can search the text of mail, which needs `headers`, `read` and `attachments`; and that can open attachments and send, also when an agent gets
these from two roles. It points out domains where anybody can get an address, such as `gmail.com`, and
shared endings such as `co.uk`. It knows only common ones.

In the file it warns about what is unused, listed twice or spelled almost like something else.
