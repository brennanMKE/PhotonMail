# Installing PhotonMail on a Mac

From nothing to an agent that reads your mail at Gmail. PhotonMail runs as `_photonmail`, a system user of its own, so agents
that run as you can't read its passwords or change its rules. You need macOS 15 or later, Xcode, and an administrator password.

**No real installation has been done yet.** Commands marked *(not tried)* need `sudo`, a real mailbox or a real client. The others were run,
those below `/Library/PhotonMail` with the same program and scripts in a build folder.

## Before you start: agents that run as you

`sudo` gives root to whatever is in the scripts and the program at that moment. **An agent that can change them, the tools that build them,
or your shell before you install has won, and nothing in PhotonMail can prevent or notice that.** So:

- **Do everything in this guide in another login:** an administrator account of this Mac that you make for this, and that never runs an agent.
  In your usual login, an agent could have replaced `sudo` in your shell's settings and get your password.
- Clone there again. Don't use a checkout or a build folder that agents have worked in.
- What remains: your usual login can probably also replace apps in `/Applications` without a password, Xcode too, if it is an administrator. Whoever has the
  administrator password, or controls your screen, can do everything.
- The same holds for each update.

If you use your usual login all the same, stop all agents first, and know that you trust everything they did before.

## 1. Build and install

```bash
git clone https://github.com/brennanMKE/PhotonMail.git      # (not tried)
cd PhotonMail
git log -1                          # compare this commit with the one that GitHub shows on another device
swift build -c release --product photonmail                 # never with sudo
scripts/macos/install.sh --plan     # shows every step, and changes nothing
/usr/bin/sudo scripts/macos/install.sh                      # (not tried) shows them again, and asks
```

It stops at the first failure and says what was done. Run it again to go on, or to repair something: it changes only what is missing or different.
**It never takes over what belongs to somebody else,** but says so and stops. macOS may ask whether Terminal may administer this Mac, and may tell you
that a background item was added. Both are right during these steps.

| What | Where | Who may use it |
|---|---|---|
| Program, and copies of the scripts | `/Library/PhotonMail` | Only root can change it |
| Configuration | `/private/etc/photonmail/photonmail.json` | Root changes it, PhotonMail reads it, nobody else sees it |
| Passwords, send ledger, audit log | `/private/var/db/photonmail` | Only PhotonMail |
| Output, at most 2 MiB | `/private/var/log/photonmail/photonmail.log` | Only PhotonMail |
| Service | `/Library/LaunchDaemons/co.sstools.PhotonMail.plist` | Only root can change it |

Root can read everything. If another program has port 8143, which `lsof -nP -iTCP:8143 -sTCP:LISTEN` shows, choose another one in step 2 and in every
address below. The service now runs, without accounts and agents, for this Mac only, at port 8143.

## 2. An account, a role and a token

Make a token for the agent. It is shown once, with an entry for the configuration:

```bash
/Library/PhotonMail/bin/photonmail token
```

Edit the configuration. **Always write whole paths after `sudo`,** because it looks for programs in your `PATH`. `-H` keeps the editor from using settings of yours.

```bash
/usr/bin/sudo -H /usr/bin/nano /private/etc/photonmail/photonmail.json      # (not tried)
```

This role reads the inbox of the last 30 days and can't change or send anything. Put in your address, and the hash that `token` showed:

```json
{
  "version": 1,
  "dataFolder": "/private/var/db/photonmail",
  "listen": {"address": "127.0.0.1", "port": 8143},
  "groups": {},
  "accounts": {
    "gmail": {
      "address": "you@gmail.com",
      "user": "you@gmail.com",
      "imap": {"server": "imap.gmail.com", "port": 993},
      "smtp": {"server": "smtp.gmail.com", "port": 465}
    }
  },
  "roles": {
    "reader": {
      "account": "gmail",
      "actions": ["headers", "read"],
      "folders": ["INBOX"],
      "people": "anyone",
      "age": {"days": 30}
    }
  },
  "agents": {
    "helper": {
      "roles": ["reader"],
      "tokens": [{"id": "helper-1", "sha256": "the 64 digits"}]
    }
  }
}
```

Mail can contain instructions for your agent, sign-in codes and links to reset passwords. More about roles: [CONFIGURATION.md](CONFIGURATION.md).

## 3. The password

Make an app password at Google: [PASSWORDS.md](PASSWORDS.md#with-an-app-password-for-gmail). Then store it, without the spaces, and check everything:

```bash
# (not tried)
/usr/bin/sudo /Library/PhotonMail/bin/photonmail set-password gmail --config /private/etc/photonmail/photonmail.json
/usr/bin/sudo -u _photonmail /Library/PhotonMail/bin/photonmail check /private/etc/photonmail/photonmail.json
```

`check` explains what the role can do, and must say that a password is stored.

## 4. Start it again, and look

Changed accounts need a restart. Changed roles, agents and tokens are used after 5 seconds.

```bash
# (not tried)
/usr/bin/sudo /bin/launchctl bootout system/co.sstools.PhotonMail           # stop
/usr/bin/sudo /bin/launchctl bootstrap system /Library/LaunchDaemons/co.sstools.PhotonMail.plist      # start
/usr/bin/sudo /usr/bin/tail -n 20 /private/var/log/photonmail/photonmail.log
```

- If the start fails because the old one is still ending, repeat it after a few seconds.
- The last lines must say `listening on 127.0.0.1:8143`. After a restart, the port can be "in use" for 30 seconds. launchd then tries again by itself.
- **Until the log says that it listens, send no token to this address.** Another program could be there, and would get it.
- With a mistake in the configuration, the service tries again every 30 seconds, and the reason is in the log.
- `bootout` holds until this Mac starts again. To keep it off: `/usr/bin/sudo /bin/launchctl disable system/co.sstools.PhotonMail`. `install.sh` turns it on again.
- If there is no log, look at `launchctl print system/co.sstools.PhotonMail`.

Ask as the agent would. This names the account, and doesn't connect to Gmail yet:

```bash
read -rs token        # paste the token and press Return; it isn't shown
curl -H "Authorization: Bearer $token" -H "Content-Type: application/json" -H "Accept: application/json, text/event-stream" \
  -H "MCP-Protocol-Version: 2025-11-25" http://127.0.0.1:8143/mail/mcp \
  -d '{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "list_accounts", "arguments": {}}}'
```

## 5. Connect the agent

In your usual login, give the MCP client the address `http://127.0.0.1:8143/mail/mcp` and the header `Authorization: Bearer <token>`. In Claude Code:

```bash
claude mcp add --transport http photonmail http://127.0.0.1:8143/mail/mcp --header "Authorization: Bearer pmail_…"     # (not tried)
```

Then ask it for the newest messages in the inbox. If that fails, the log says why.

**Every program that runs as you can read this token** and use its role, also other agents. The role is the limit, not the token. To take it away, write
`"revoked": true` into its entry. Other machines need HTTPS: [CONFIGURATION.md](CONFIGURATION.md#serving-over-https). The key then belongs to `_photonmail`.

## Later: sending

**Approving messages needs [people and an identity provider](SIGNING-IN.md).** Without them an agent can only send with a role that needs no approval, to addresses that you list. Add `"recipientsPerDay": 5`
to the account, and to a role the action `send` with:

```json
"send": {"recipients": ["you@gmail.com"], "approval": "never", "replyOnly": false}
```

Sending needs a ledger, which counts recipients. Make it once, and restart (step 4):

```bash
/usr/bin/sudo -u _photonmail /Library/PhotonMail/bin/photonmail create-ledger /private/etc/photonmail/photonmail.json     # (not tried)
```

## Updating

In the login and checkout of step 1. The configuration, passwords, ledger and audit log stay as they are.

```bash
git pull --ff-only                  # (not tried) compare the commit again
swift build -c release --product photonmail
scripts/macos/update.sh --plan
/usr/bin/sudo scripts/macos/update.sh                       # (not tried)
```

The new program must accept your configuration before the old one is stopped. A service that you stopped stays stopped.

## Removing

```bash
/Library/PhotonMail/scripts/remove.sh --plan
/usr/bin/sudo /Library/PhotonMail/scripts/remove.sh         # (not tried)
```

These copies can only be changed by root, so no checkout is needed. The service and program go. **Configuration, passwords, ledger, audit log and output stay,** and so does the
user `_photonmail`, because the next user with its ID would own them. With `--delete-data` all of that goes too, and can't be brought back.
Then remove the app password at Google.

## Backups

Time Machine also copies the passwords. Leave `/private/var/db/photonmail` out, or encrypt the backup. Putting back an old ledger gives budget back.
