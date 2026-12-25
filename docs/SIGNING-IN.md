# Signing in

People open PhotonMail in a browser and sign in with an identity provider of their own, such as Portiko (#0054). Any
provider with OpenID Connect works. PhotonMail has no passwords of people and stores none.

Without `people` and `signIn` in the [configuration](CONFIGURATION.md) there are no such pages, and nothing else is different.

**No real provider was tried yet:** all of this is tested with an invented one on the same machine.

## Setting it up

You need HTTPS, a name for the machine and a `dataFolder`: see [Serving over HTTPS](CONFIGURATION.md#serving-over-https).

1. **Register PhotonMail at the provider** as an application for the web, with this address to return to. `home` is your name for
   the provider, in lower case letters, digits and `-`:

   ```
   https://mail.example.com:8443/mail/people/sign-in/home/callback
   ```

2. **Add the provider** to the configuration. The issuer must be written exactly as the provider writes it, with `https`:

   ```json
   "signIn": {
     "address": "https://mail.example.com:8443",
     "providers": {"home": {"issuer": "https://id.example.com", "clientID": "photonmail"}}
   }
   ```

3. **Store the client secret,** if the provider gave you one, and start PhotonMail again:

   ```bash
   photonmail set-client-secret home --config photonmail.json
   ```

4. **Find out who you are.** Open `https://mail.example.com:8443/mail/people` and sign in. You are refused, because nobody is in
   the file yet. `serve` writes on standard error, or in its `--log`, what belongs there:

   ```
   somebody signed in who isn't in "people", … "people": {"name": {"issuer": "https://id.example.com", "subject": "248289761001"}}
   ```

   Make sure that this was you: anybody with an account at the provider can cause such a line.

5. **Add yourself,** and write whose each account is. Then start PhotonMail again:

   ```json
   "people": {"Ann": {"issuer": "https://id.example.com", "subject": "248289761001", "owner": true}},
   "accounts": {"work": {"person": "Ann", "address": "ann@example.com", …}}
   ```

`photonmail check` explains all of it, and shows the address to register.

## Who is who

- **A person is an issuer and a subject,** the provider's own ID for them. Never an email address, because an address can pass to
  somebody else.
- **Every account belongs to one person,** and so does every agent: its roles can't be for accounts of two people.
- **Each person sees only what is theirs:** their accounts and agents, the messages that wait, and what became of others. This also goes
  for the owner of the server.
- **One person has `"owner": true`.** Only they can turn sending on again after it was stopped. It gives nothing else.

## Approving a message

A message of an agent whose role needs an approval waits for at most 24 hours. The first page lists it.

1. **Open it and read all of it.** The page shows what would really go out: every recipient with those in Bcc, the subject, the text and all
   warnings. Look at the addresses, not at the names: the agent chose those.
2. **Press "Sign in to approve".** The provider asks you to sign in again. It doesn't show the message, so **only sign in there right after
   you read a message here.** If it asks when you didn't press anything, or a second time, don't:
   that could approve a message that you never saw.
3. Back in PhotonMail, the page says whether it worked. The message is then sent within 15 minutes, once.

- **Each approval needs a sign-in of its own,** at that moment, by the person whose account it is. It is good for exactly the bytes and
  recipients that you saw.
- **One at a time.** You have 10 minutes to sign in. If you press the button for the same message again, only the last one counts. If you ask for something
  else in the meantime, both are cancelled, and you can approve nothing for 10 minutes. Turning down still works. If you see that page and didn't ask
  twice, somebody may have a copy of your session: don't sign in on any page that is open, and tell the owner of the server. Signing out doesn't end
  the copy: they have to [sign everybody out](#the-file-sign-in).
- "Turn down" needs no sign-in, because it only stops something. The agent hears that the message wasn't sent. If the message is on
  its way already, it may be too late: the page says so, and the list says what became of it.
- **The provider's clock must not be behind PhotonMail's, and at most 5 seconds ahead.** If it says that you signed in before you pressed the
  button, or in the future, nothing is approved. A sign-in that PhotonMail knew before doesn't count either.
  One gap is left: a provider that doesn't ask you again, and whose clock is ahead by up to 5 seconds, could name a sign-in from up to 5
  seconds before the button that PhotonMail doesn't know of, because it was for something else, or before PhotonMail was started again.
- **At most 100 approvals a day for each person,** and 900 for all but the server's owner together.
- The file `approvals` in the `dataFolder` has the sign-ins that were used, for a day. If it can't be read or written, nothing is
  approved, and `serve` says why. Don't remove it while PhotonMail runs.
- The [audit log](PLAN.md#audit-log) has `approve`, `reject` and `continueSending` with the person, and the hash of the message. The same hash is in the
  records about sending it. A refused approval has the reason, such as `signInTooOld`, `signInCancelled`, `signInUsed` or `otherPerson`.

### Turning sending on again

If agents go over their limits again and again, PhotonMail [stops all sending](SEND-LEDGER.md#the-stop-switch). Then the first page of the
server's owner says so, and has a button for turning it on, which needs a fresh sign-in too. First look into the audit log. Recipients that were
counted still count.

## Taking somebody out

Write `"revoked": true` in their entry. A running `serve` sees it about 5 seconds later. Then at once:

- they can't sign in, and their sessions are over, in every browser;
- the tokens of their agents are revoked;
- their waiting messages are dropped.

This holds also if you remove their entry with their accounts, although that needs a restart for the rest. As always, **a file with an
error changes nothing**, so read what `serve` says.

Somebody who comes back has to sign in again, and their agents need new tokens or a restart. If you take somebody out while `serve`
isn't running, and let them in again within 8 hours, a browser that was signed in before still is. To prevent that, remove the
file `sign-in` as described below.

## What protects the pages

- **A session lasts 8 hours.** It is a signed cookie, only for this name and only over HTTPS. Signing out removes it from the browser.
  A copy of it works until it ends. Whoever has one sees what you see and can turn messages down. **They may even get you to approve a message of
  theirs,** if they can also open pages in your browser and see its addresses: [TRUST.md](TRUST.md) says how. PhotonMail accepts each answer of the provider
  once, from the first browser that brings it, whether or not it worked there, and has one open question for each person. That doesn't help
  if you sign in on a page that they opened while you have no question open. **So sign in only right after pressing the button yourself.** They can
  also keep you from approving, for as long as the copy works.
- **A flood of invented answers** reaches the provider at most 120 times a minute, and 30 times from one address. While it lasts, nobody new may be able to
  sign in. Who is signed in has a limit of their own and can approve, unless there are millions of answers within 15 minutes: then all may be refused.
- **Agents' tokens open no page,** and a session is no token. A request with an `Authorization` is refused there.
- Forms of other sites are refused. No page can be shown inside another, none has a script, and browsers keep no copy.
- Text from mail and agents is shown as text. What can't be seen, such as direction marks, is shown as its number.
- **PhotonMail asks the provider directly, over HTTPS.** An issuer with `http` is refused, also on this machine: another program could take
  its port and sign in as anybody.
- The [audit log](PLAN.md#audit-log) has every sign-in, `signIn` with `allowed` or `refused`, and the person. It is written just after
  the decision, because a page never waits for the disk. If too much waits to be written, nobody gets in. Of refused strangers it has at most
  1,000 between two starts, and `serve` names at most 20.

## The file `sign-in`

It is in the `dataFolder`, as private as the [passwords](PASSWORDS.md), and never in the configuration or a log. One line of JSON:

| Key | Value |
|---|---|
| `version` | `1` |
| `cookieKey` | 64 hexadecimal digits. PhotonMail makes it, and signs the cookies with it |
| `clients` | For each provider with a client secret: `provider`, `issuer`, `clientID` and `secret` |

- A client secret is only sent to the issuer and for the client that it was stored for. If the configuration names another, it isn't used.
- **To sign everybody out,** stop PhotonMail, remove the file, store the client secrets again and start it. Nothing else is lost.
- If the file is damaged or others can read it, nobody can sign in, and `serve` says why. Agents go on.

## Providers that can't be used for approving

Approving needs a sign-in at that moment. The provider must ask again when PhotonMail says so, and tell in the ID token
when it did, as `auth_time`.

| Provider | What `check` says |
|---|---|
| Apple | It can't: its tokens have no `auth_time` |
| Google | Probably not: its documentation doesn't promise it |
| Others | It can't be known without asking. If `auth_time` is missing, every approval is refused |
