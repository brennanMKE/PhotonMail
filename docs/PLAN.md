# PhotonMail: initial plan

PhotonMail lets AI agents work with email through scoped roles. It runs as middleware in
[PhotonHTTP](https://github.com/brennanMKE/PhotonHTTP) and builds on that project's code. It holds
the account credentials, speaks IMAP and SMTP to the mail provider, and enforces what each agent
may do. This is the starting plan: names, defaults and file formats below are proposals until a
milestone settles them.

## 1. Priorities

When two of these conflict, the higher one wins.

1. **No agent can exceed its role.** Limits are enforced in code, never by a prompt.
2. **No mail is sent by mistake.** Sending needs approval by default and is always rate limited.
3. **Efficiency.** Little CPU, memory and network use, especially when idle.
4. **Features.**

## 2. Scope

**In:** IMAP (read, search, label, move, save drafts), SMTP submission, MIME, roles, approvals,
send limits, an audit log, an MCP interface for agents and a command line for the owner.

**Out:**
- Being a mail server or relay.
- POP3: it has no folders, flags, search or drafts for a role to act on.
- Permanent delete. Agents can move mail to Trash at most.
- Bulk or marketing mail, at any setting.

## 3. How it fits together

```
agent ── MCP ──> agent interface ──> policy ──> mailbox ── IMAP ──> provider
                                       │
                                       └─────> outbox ─── SMTP ──> provider
                                                 ▲
owner ── approve / reject ───────────────────────┘
```

- Every agent request passes through **policy**. No other path leads to the mailbox or outbox.
- The **outbox** is the only code that can reach SMTP.
- The owner's approval channel is separate from the agent interface.

### Running inside PhotonHTTP

**Decided 2026-12-23:** PhotonMail is middleware in PhotonHTTP and uses what that project already
has. The two projects coordinate on design, architecture and testing.

- One value goes in the server's chain. As `HTTPMiddleware` it answers agent requests under its own
  path and passes everything else on. As `ServerComponent` it owns the mail connections, which
  start and stop with the server.
- PhotonHTTP supplies the HTTP server, TLS, Unix sockets, byte buffer, transports and in-memory
  test transports. PhotonMail doesn't write its own versions. Something missing that isn't about
  mail is proposed to PhotonHTTP first.
- PhotonHTTP's `docs/PRIORITY.md` applies: PhotonMail adds no cost and no shared state to requests
  that aren't for it, and never blocks an event-loop thread.
- A middleware doesn't own the listeners, so it can't rely on the server listening only on
  loopback. It checks the connection of every request for its paths (#0015).
- A mail failure must not stop the server. An error thrown from a component's `run` shuts PhotonHTTP
  down, so PhotonMail handles its own failures and reports itself unavailable.

### Mail work runs outside the request

**Decided 2026-12-23:** no HTTP request waits for mail work. A request sends an event into the mail
system and is answered at once; results come back as events.

```
request ──> check ──> bounded queue ──> mail system (tasks) ──> IMAP / SMTP
   │                                          │
   └── 202 and an operation ID                └──> events ──> agent's stream (SSE or WebSocket)
```

- **In.** The handler checks the connection and token, puts a command in the account's bounded
  queue without waiting, and returns `202 Accepted` with an operation ID. If the queue is full or
  closed, it returns 503. It never touches a mail connection, the ledger or an account's state.
  Each account has its own queue, found through a map that never changes after startup. A limit per
  agent keeps one agent from filling it.
- **Out.** Each agent has a stream with a bounded buffer. Server-Sent Events are the default: they
  are plain HTTP, and MCP over HTTP already answers a call with an event stream. WebSockets are for
  interactions that need both directions on one connection.
- **`202` means accepted, not done.** For a send it means "waiting for approval", never "sent". It
  isn't durable either: a crash loses commands that haven't started. An agent that hears nothing
  repeats the command with the same key.
- **Operation IDs** are an HMAC of the account, the agent and its key, using a server secret kept across
  restarts. It is a part of the send ledger (#0048). Submitting needs no lookup, IDs can't be guessed, and the account's task drops
  duplicates. The same key with a different command is an error. Without a key the ID is random.
- **Lost streams.** A result stays available by operation ID for a limited time, to the same agent
  only. Reads are cancelled when nobody wants them. An accepted change or send carries on, and an
  agent repeating it with the same key gets the first result instead of a second action. That holds
  while the result is kept: afterwards the key is forgotten too, so preventing a second send for
  longer is the ledger's job, also after a restart ([SEND-LEDGER.md](SEND-LEDGER.md)). A command that was refused or not done can be repeated.
- **Following one command.** An MCP call opens a stream for just that command (#0034). Its outcome goes there
  only. If the stream is left, a read is stopped, whatever other streams the agent has. The command keeps its
  place until the stream is gone, so results that nobody collects stay few. A change goes on, and its outcome is
  kept like any other, so the same key finds it (#0041). It keeps its place until it starts, so an agent can't queue
  more changes by leaving.
- **Slow agents.** When an agent's buffer is full its stream is closed. The mail system never waits
  for an agent.
- **Inside.** One task owns each account's connections, and one task owns the ledger. Policy and
  limits are checked there, and the token again, so an accepted command can still be refused, with
  an event saying why.
- **Threads.** Mail work is Swift tasks on Swift's own pool, which has about one thread per core.
  The tasks start from the server component, not from a handler, so they don't run on PhotonHTTP's
  event loops, where parsing would delay connections.
  PhotonMail creates no threads and no dispatch queues, and nothing blocks a pool thread. Forcing
  the ledger to disk does block, so it uses PhotonHTTP's blocking pool. Long parsing is done in
  pieces, so it doesn't hold a core.
- **Shutdown.** When the server drains, new commands get 503, streams end, commands that haven't
  started are reported as not done, and a send in progress is recorded before the task ends. For that, the
  sender, the ledger and the audit log run around the server, not in its component ([OUTBOX.md](OUTBOX.md)).
- **New mail** (#0053). One more task for each account owns the connections that wait for new mail, one for each folder that
  somebody watches ([WATCHING.md](WATCHING.md)). Its news goes to the agents' event streams through the account's task.
- **Accounts from the configuration** (#0049). `ConfiguredMail.connected` makes them. Passwords come from one `PasswordSource`, asked for
  each connection. They are in a file ([PASSWORDS.md](PASSWORDS.md), #0030). The audit log is in `dataFolder`, the ledger in a
  folder of its own in there.

- **People** (#0054). `PeopleSite` answers everything below `/mail/people` for browsers, with `SignIn` of PhotonHTTP. It reads what is in
  memory, and puts what needs the disk into the bounded queue of `PeopleDesk`, one task that runs in `MailBackground`. What somebody approves or turns down goes the same way to
  `OwnerDecisions` (#0055), and the page that follows shows what came of it. During a sign-in, and
  only then, a request waits for the identity provider. [SIGNING-IN.md](SIGNING-IN.md) describes it.

Requests still share three things, each behind a short lock that is never held while waiting, nor
together with another:

| Shared, for each account | What a request does with it |
|---|---|
| The queue | Adds a command or a new stream |
| The result store | Fetches a finished result. Before adding to the queue, takes one of the agent's places, which are counted here so that the limit per agent needs no third lock |

| Shared, for the whole service | What a request does with it |
|---|---|
| The token registry (#0032) | Copies a reference to the list of token hashes, then compares outside the lock |
| The roles of the agents (#0044) | Copies a reference to them. They change with the configuration |
| The people (#0054), only for their pages | Copies one person's entry. Whether a session counts is asked without a lock |
| The answers of identity providers that arrived (#0055), only when somebody comes back from one | Looks up and adds a few bits in a table of fixed size |
| The outbox and the list of submissions, only for people's pages | Copies references to the messages |

A request also reads the map of accounts, which never changes, and its own stream, which it shares
only with the account's task. Opening a stream is a command too, so it needs no shared table.
Requests for paths that aren't PhotonMail's touch none of this. **The owner approved the first two locks on 2026-12-23,** on PhotonMail's own paths only. Others
inside PhotonMail are allowed if they never block a request or its response. #0012 benchmarks them under contention.

Proposed targets:

| Target | Job |
|---|---|
| `MailCore` | Bounded line and literal reading, addresses, message and MIME parsing and writing. Also SHA-256, which `AgentInterface` and `PhotonMail` share |
| `IMAP` | IMAP client state machine |
| `SMTP` | SMTP submission state machine |
| `MailTransport` | Mail connections over PhotonHTTP's transports: deadlines, TLS rules, send certainty, the login that IMAP and SMTP share |
| `Policy` | Roles, scopes and decisions; pure functions with no I/O |
| `Outbox` | Drafts, approvals, send limits, the send ledger. `SMTP` imports it, never the reverse |
| `AuditLog` | Append-only record of requests and decisions |
| `AgentInterface` | Agent tokens, the MCP messages, and strict JSON reading and writing, which the configuration uses too. It doesn't import `Outbox`, so it can't approve |
| `PhotonMail` | The PhotonHTTP middleware and component that ties the rest together, with the REST routes and MCP tools, the pages for people, and the configuration with its explanation in words. The only target with PhotonHTTP's `OpenIDConnect` |
| `PhotonMailCommand` | The `photonmail` program: command line, and a server with only PhotonMail in it, with TLS from PEM files, which PhotonHTTP's `ACME` product reads on macOS. Named so because `photonmail` and `PhotonMail` collide on a case-insensitive disk |
| `MailTestSupport` | Transport faults and scripted IMAP and SMTP servers, over PhotonHTTP's in-memory transports |
| `MailBench` | Benchmarks, for development only; not a product |

## 4. Roles

A role grants **actions** within **limits**. Everything not granted is refused.

- **Actions:** `headers`, `read`, `attachments`, `label`, `move`, `draft`, `send`. They name what
  the agent does, not the protocol, so JMAP or a provider API could be added later without
  changing roles.
- **Limits on mail:** account, folders, people, age. People are named **groups** of addresses and
  domains, such as "Boat Project", and mail matches when a member is in From, To or Cc.
- **Limits on sending:** allowed recipients, reply-only (existing threads), approval, rate.

```json
{
  "roles": {
    "support": {
      "account": "work",
      "actions": ["headers", "read", "draft", "send"],
      "folders": ["Support"],
      "people": "anyone",
      "age": {"days": 90},
      "send": {
        "recipients": "anyone",
        "approval": "always",
        "replyOnly": true,
        "recipientsPerMessage": 3,
        "recipientsPerDay": 20
      }
    }
  }
}
```

This is part of the file; [CONFIGURATION.md](CONFIGURATION.md) describes all of it.

Rules:
- Each agent has its own token, stored only as a hash, revocable without affecting other agents.
  It may have two for a while, so that one can be replaced.
- A token is `pmail_` and 64 hexadecimal digits (256 random bits), accepted only as
  `Authorization: Bearer`. The stored form is the agent, the token's ID and its SHA-256. A token's ID
  is never used again.
- Checks run in this order: the connection, `Host`, `Origin` and proxy rules (403), then the token
  (401), then the path. Each refusal is the same for every path, so it doesn't tell what exists.
- Revoking a token refuses its new requests and waiting commands, and ends its open streams. A change
  that is already running is finished.
- **A changed configuration is used without a restart** (#0044, #0046): tokens and roles only. New tokens and changed roles
  count only if the whole file can be used. Revoking only takes access away, so it counts at once in every file without
  a mistake, also if the rest needs a restart. Old tokens
  are refused first, then roles change, then new tokens are accepted. Whoever needs both looks up the role first and then
  asks whether the token is valid, so a revoked token never gets what a new role allows. A revoked token can't come
  back until a restart. If no token is left, nobody gets in.
- Mail outside a role looks the same as mail that doesn't exist. The error lists what the role
  *can* see and tells the agent to say so, so it doesn't answer with the wrong folder's mail.
- Agents can't read or change roles, limits or approvals.
- Search obeys the role too. A role can't search a field it can't read (no body search with only
  `headers`), and results are filtered by the role's limits before they are counted or returned.
  Otherwise search answers questions about mail the role can't see.
- `photonmail check` validates the config and explains in words what each role allows.

### Audit log

`AuditLog` (#0033) writes one line of JSON for each request and decision to `audit.jsonl`, in a folder
of its own.

- **No record, no action.** The mail system records first and refuses the action if that fails. HTTP
  handlers never record, because it waits for the disk. For reading, the action is giving the mail to
  the agent: the record is written when the mailbox has answered, because only then the decision is known.
- **People** (#0054) have their name from the configuration, their issuer and their subject in the records of what they did.
- **No free text.** Reasons are a fixed list. The module can't import `Policy`, so `PhotonMail`
  translates its refusals. Only sending records addresses.
- **Power cuts.** A record about sending is forced onto the disk before the action goes on. The others
  survive a crash of PhotonMail, but a power cut may lose the last ones.
- **Private.** The folder and the file are checked for each write, with their access control lists on macOS. If one can't be
  used, the owner is told why on standard error, once until it changes.
- **Limits.** A file is replaced at 10 MB and 10 old ones are kept. There is no limit on their age.

### Reading mail

`ReadingWorker` in `PhotonMail` (#0037) does an agent's reading. One command does this, in order: find
the role as it is now, refuse what needs no mailbox, look at the message's header and decide, fetch the
text or file and decide again, write one audit record, answer.

- **Hidden is missing.** The answer for a message outside the role, one that doesn't exist and one that
  the server has trouble with is the same value. It says what the role can see, from the role alone. The
  audit log has the real reason.
- **The header comes first, in a round trip of its own.** So a hidden message is never fetched, and takes
  about as long as a missing one, however large it is.
- **References and marks can be made up.** They only say where to look, and the role is checked each time.
- **A search is one record,** also when mail outside the role was found. It says `allowed`, not which
  messages the agent got.
- **Pages.** Results are filtered first. A full page always has a mark for going on, even if nothing
  follows. The mark is the last UID on the page.
- **A search stops** after looking at 1,000 messages, and at the next lower multiple of 1,000 in the
  UIDs. That number is the mark, so it names no message. It looks at about 2,000 at most.
- **Mail is marked** with the type `Untrusted`. Replies say what was cut off, doubtful or invisible.
- **Sizes.** 256 KB of text, and files up to 1,000,000 bytes, because a result is kept in memory.

### Changing mail

The same worker makes changes (#0041), so one account's reads and changes never overtake each other. In order: find the
role as it is now and refuse what needs no mailbox; then, in one `Mailbox.change`, look at the header, decide, write
the record `allowed`, and make the change; write the outcome; answer.

- **Hidden is missing,** as for reading. A destination is looked up only once the role may see the message.
- **No record, no change.** If only the record of the outcome can't be written, the agent still gets the true
  answer. `allowed` with nothing after it means unknown.
- **Three outcomes:** done, not done and uncertain. Nothing repeats an uncertain change, and its key gives the same
  answer again.
- **Kinds of folders come from the server's list.** If it marks no folder as Trash, every destination is unknown, and
  moves are refused.
- **What the server says stays here.** Agents get PhotonMail's own words for each reason.
- **Drafts** are plain text from the account's address, with at least one recipient and no Bcc.

### Telling about new mail

[WATCHING.md](WATCHING.md) describes it (#0053). Each new message is checked with the rules of a search, against the role as it is
when the agent would be told. If the role sees none of them, nothing happens: no event and no record. News comes at fixed times,
so that it doesn't tell when hidden mail came.

### REST and MCP

[API.md](API.md) describes both (#0034). They share one translation to `ReadingCommand` and one from its reply to
JSON, and decide nothing about permissions, except that an account without a role looks like one that
doesn't exist. `Untrusted` text can only be written into a field named `untrusted`. Replies are written in pieces of
about 16 KB, so a large one doesn't hold an event loop.

### What still leaks

An agent whose role is limited to some people can learn a little about the other mail in
a folder that it can see:

| What | How | Made smaller by |
|---|---|---|
| That about 1,000 hidden messages or more match a search, and roughly where | The page isn't full and has a mark | The mark is a round number |
| Whether, and about how many, hidden messages match a search | It takes longer, because their headers are fetched and checked | Mail too old for the role is left out of the server's search |
| About how much mail arrives in the folder | UIDs of its own messages have gaps | Nothing |
| That very much hidden mail came within seconds, while it watches the folder | News comes later than usual | At most 200 messages are looked at every 10 seconds, so fewer don't show |

The second one matters most: a role that may search text could test for words in hidden mail by timing.
Adding the role's people to the server's search would nearly end it, but servers differ in how they
search addresses, so mail that the role may see could go missing. Not done; the owner may decide otherwise.

## 5. Sending

### Approval

1. The agent submits a draft. PhotonMail builds the final message and checks it against the role.
2. The owner sees the real recipients (including Bcc), subject, body and attachments.
3. Approval is tied to a hash of the exact message bytes and recipient list. Any change cancels it.
4. An approval works once and expires.
5. Limits are checked when a draft is submitted and again just before sending.

A role may skip approval only if it also has a fixed list of allowed recipients.

`MessageOutbox` in `Outbox` (#0042) does this, and [OUTBOX.md](OUTBOX.md) says how. In short:

- Messages wait in memory for at most 24 hours. An approval is good for 15 minutes.
- What the owner sees is read back from the final bytes.
- The role, the token and the stop switch are asked again right before the final dot.
- There is one attempt. A refused or failed one needs a new approval.
- `SMTP` accepts only an `ApprovedMessage`, which only the outbox can make.
- A person approves with a fresh sign-in (#0055). `OwnerDecisions` in `PhotonMail` is the only place that makes an `OwnerProof` or turns sending on
  again, and `scripts/check_rules.py` makes sure of it.

### Rate limits

Limits count **recipients** (To, Cc and Bcc together), because one message can have thousands.

| Limit | Proposed default | Who can change it |
|---|---:|---|
| Recipients per message | 10 | Owner, in the config |
| Recipients per hour, per agent | 20 | Owner, in the config |
| Recipients per day, per agent | 50 | Owner, in the config |
| Recipients per day, per account | None: must be written. 100 is suggested | Owner, in the config |
| Absolute ceiling per day, whole service | 500 | Nobody: fixed in the code |

- **Limits apply to approved mail too.** Approval doesn't bypass them.
- **Count first, then send.** Recipients are recorded on disk before the message goes to SMTP,
  never in cleanup code, which may not run to completion at shutdown.
  If the ledger can't be read or written, nothing is sent.
- **Restarts don't reset anything,** and neither does moving the clock back.
- **No blind retries.** If the connection drops after the message body was sent, it may have been
  delivered. It is marked "unknown" for the owner to decide. That starts when the final dot is handed
  to the transport and ends when the server's reply has been read (`SubmissionResult` in `SMTP`).
- **Over the limit means stop, not queue.** A backlog must not go out when the window reopens.
- **A stop switch** halts all sending at once. Repeated limit hits trip it automatically, and
  only the owner can turn sending back on.

`SendLedger` in `Outbox` (#0038) does the counting and has the switch. [SEND-LEDGER.md](SEND-LEDGER.md)
says how, and has the rule for time. In short:

- An hour and a day are measured with a clock that nobody can set. Time while the machine is off doesn't
  count, so limits can last longer but never shorter.
- A message that wasn't sent still counts.
- 10 requests over a limit within an hour turn the stop switch on.
- A missing ledger stops sending. Only the owner's command `photonmail create-ledger` makes one.
- It knows which commands were sent, so a repeated one never sends twice.

One gap can't be closed here: a mailing-list address counts as one recipient, however many
people it reaches. The approval screen and recipient allowlists are the protection.

## 6. Threats

| Threat | Answer |
|---|---|
| Mail containing instructions for the agent (prompt injection) | Assume the agent can be fooled. Roles, approval and limits hold regardless. Mail content is marked as untrusted in tool results |
| Private mail leaked in a reply | Approval shows the full message; reply-only and recipient allowlists |
| A `Reply-To` that redirects a reply | Changed reply addresses are pointed out at approval |
| Header injection through a subject or name | CR, LF and NUL refused in header values; headers are built only by our writer |
| Hostile or malformed mail | Bounds-checked parsers with limits on size, header count and nesting |
| Credentials leaking | Never in logs, errors, audit records or agent results |
| Interception | TLS required with certificate checks; never falls back to cleartext |
| Requests from strangers on the network, or from a web page | HTTPS, and a token on every request (M3). Until then only this machine by default, checked by the middleware on each request's connection (#0015); `Host` and `Origin` checked, which also stops DNS rebinding |
| Text that misleads the owner at approval, in `photonmail check` or in the audit log | Text from agents and mail is shown with control characters, terminal escapes and direction marks made visible; addresses are shown in full |
| A flaw in a public site served by the same process | It would share memory with the mail credentials, so the default is a separate PhotonHTTP process for mail |

**The hardest one:** an agent with a shell, running as the same user as PhotonMail, can reach
whatever that user can. A token doesn't stop it from reading PhotonMail's files or running the
approve command. So the service runs as a different user from the agents, and a person proves that they
are there by signing in again for each approval (section 10). What remains: an agent that controls the
person's browser or screen could still trick them, and whoever controls the identity provider can approve.

## 7. Efficiency

The principles come from PhotonHTTP's `docs/PERFORMANCE.md`, but the workload differs. PhotonHTTP
repeats a small request millions of times. PhotonMail spends most of its life idle or waiting for
a mail server, so the costs that matter are **idle work, round trips, bytes fetched and memory
per message**.

- **Sleep when idle.** Use IMAP IDLE where the server has it, instead of polling. IDLE watches
  one folder per connection and is only held open while an agent listens (#0014, #0053).
- **Few round trips.** Reuse connections and pipeline IMAP commands where that is safe.
- **Fetch only what is needed.** Headers and structure first, then single body parts. Never
  download an attachment to show a subject line.
- **Sync changes only,** using UIDs and, where supported, CONDSTORE/QRESYNC.
- **Stream large content.** Memory use must not depend on attachment size.
- **Bounded everything.** No unbounded buffers, queues or caches.
- **One owner per connection.** Accounts share no mutable state. The send ledger has one owner
  task, because a limit on the whole service needs one count. Requests never wait for either
  (section 3).

A goal without a measurement doesn't count as met. The limits are set in each milestone's issues.

| Cost | How it is measured | With |
|---|---|---|
| Idle work | Wake-ups asked for in a period, and sends in it | `ManualClock.wakeUps(in:)`, `CountingTransport` |
| Round trips | Commands in a scripted exchange | The `commands` that `ScriptedServer.run` returns |
| Bytes fetched | Bytes, sends and receives in each direction | `CountingTransport`, or `TestConnection.counts` |
| Memory for each message | The largest buffer given for receiving | `CountingTransport.Counts.largestReceiveBuffer` |
| Time and allocations | Release build, by hand | `MailBench` ([benchmarks/README.md](benchmarks/README.md)) |
| Waiting at the hand-off, and threads competing | 16 and 64 connections over loopback | `MailBench contention` and `together` |

### Swift features to use

| Feature | Where |
|---|---|
| Noncopyable types (`~Copyable`) | An approval is consumed by sending, so using it twice doesn't compile |
| Access control | Only `Outbox` can create the value that `SMTP` needs to send, so unapproved mail has no route |
| Generic type states | A read-only mailbox session has no methods that change mail |
| `Span` / `RawSpan` | Parse in place, bounds-checked, without copying |
| Value-type state machines | `mutating func handle(_ event:) -> Action`: no I/O, tested without a network |
| Structured concurrency | Account and connection lifetimes are task trees; stopping the service stops everything |
| Typed throws | Protocol errors without existential boxes in parsers |
| Strict concurrency | The compiler rejects accidental sharing |

Conventions kept from PhotonHTTP: Swift 6 language mode, no package dependencies except
PhotonHTTP (otherwise system libraries only), Swift Testing, a reference parser with differential tests that split input at
every byte, and measuring before optimizing.

## 8. Ideas from MailBroker

MailBroker is an existing, separate project in Go. It gives agents **read-only** access to mail
from chosen groups of people and tracks which threads need a reply. PhotonMail also acts on mail:
labelling, moving, drafting and sending.

**Borrow:**

| Idea | In PhotonMail |
|---|---|
| Groups of people as the unit of access | A limit in roles (section 4) |
| Read-only enforced by our own code, because an app password can do everything | `EXAMINE` and `BODY.PEEK[]` for roles that can't change mail, plus tests that list every command sent |
| Separate agent and owner interfaces; neither serves the other's functions | Section 3 |
| Touch ID login that shows a matching code, so a prompt you didn't start is recognizable | Approvals (section 10) |
| A thin MCP command that forwards to the service and holds no data or credentials | `photonmail mcp` |
| Untrusted-content notice in tool descriptions and at the top of each result | From M3 |
| Errors that say what the agent can see | Section 4 |
| Messages identified by `Message-ID`, falling back to folder, UIDVALIDITY and UID | M2, for threading only. The sender chooses the `Message-ID` and can copy another message's, so access checks and fetches use account, folder, UIDVALIDITY and UID |
| Threads from the provider's IDs, or built from `References` and `In-Reply-To` | M2 |
| Quoted replies trimmed from the text agents get | M3; it also saves agent tokens |
| Aliases count as you only once you confirm them | Reply handling, M4 |
| "Test connection" before an account is saved, with provider presets | M2 |
| Sandbox instructions for each agent tool | M3 docs |

**Consider later:** "needs reply" and "waiting on them" status, with deadlines in business days.
It is MailBroker's best feature, but needs stored mail (section 10, decision 5).

**Do differently:** keep a connection open with IDLE instead of polling every few minutes.

**Decided 2026-12-23:** PhotonMail owns drafting and approved sending, and MailBroker stays
read-only. Its issues #0039 and #0040 are closed in favour of this plan. Two of their criteria
carry over to M5: a sent reply threads correctly (`In-Reply-To`, `References`), and it appears in
Sent, saved by the provider (Gmail does this) or by us with `APPEND`.

## 9. Milestones

Each ends with passing tests. Automated tests use scripted servers, never a real mailbox.

- **M0 Foundations.** Package on PhotonHTTP, bounded reader, mail connection, test support, a
  middleware skeleton with its request checks, efficiency measures, CI. Also the decisions and
  the TLS spike that M2 can't start without (#0010, #0013, #0014).
- **M1 Messages.** Parse and write headers, addresses, MIME, encoded words and charsets.
  *Done when* malformed fixtures never crash or exceed limits.
- **M2 IMAP, read-only.** TLS, login, folders, search, partial fetch, IDLE, reconnect.
  *Done when* a test proves no command that changes the mailbox can be sent.
- **M3 Roles and agents.** Policy, tokens, audit log, MCP tools, `photonmail check`.
  *Done when* every action is tested both granted and refused. **First useful release:** agents
  can read and search.
- **M4 Organize and draft.** Label, move, Trash, and drafts saved to the account. A move needs the
  server's `MOVE`; without it, it is refused. `COPY` and then deleting the original isn't used, not even
  with `UID EXPUNGE`: where folders are labels on one message, that could delete both (#0039).
- **M5 Send.** SMTP submission, approval, limits, the ledger and the stop switch.
  *Done when* tests cover a 100,000-recipient message, a loop of 100,000 single messages, a crash
  at each step of a send, a full disk and a clock moved back, and none exceeds the limits.
- **M6 Release.** Linux, packages, service files, install guide.

Sending comes last on purpose: roles, audit and drafts are proven before anything can leave.

## 10. Decisions

### Decided by the owner, 2026-12-23

- **PhotonMail is its own Swift package on top of PhotonHTTP.** People run one program,
  `photonmail`. The stock `photon` doesn't load it.
- **Interface: HTTPS with a certificate.** A REST-like API, and MCP over HTTPS, possibly on its own
  port. Slow work still answers `202` with an ID, and the result comes later (section 3).
- **It runs on a company network or homelab,** so agents reach it over the network. It should work
  well with Tailscale, which provides certificates.
- **iCloud is not a target.** PhotonMail connects to IMAP and SMTP servers.
- **Locks inside PhotonMail are allowed** if they never block a request or its response.
- **PhotonMail runs as its own system user,** and mailbox passwords are in a file that only this user can
  read. An administrator sets it up once ([TRUST.md](TRUST.md), option B; #0010, #0030, #0052).
- **No received mail is stored on disk** ([STORAGE.md](STORAGE.md), option 1; #0014).
- **Agents are told about new mail** in the folders that their role can see (#0053). A connection waits with
  IDLE while there is an agent to tell ([WATCHING.md](WATCHING.md)).
- **A person approves a message with a fresh sign-in** at an identity provider that the owner of the server
  runs: they see the exact message, then sign in again, for example with a passkey (#0055). Portiko is the
  first provider. This replaces `sudo` and Touch ID as the proof.
- **Several people use one server,** invited by its owner. Each has their own mailboxes and agents, and approves
  only their own messages. The server's owner can't approve for them (#0054). **At first there is one person:** the
  owner uses PhotonMail on their own Mac and refines it before more people come. So the rules between people are
  built in from the start, but invitations wait.
- **The first real mailbox is at Gmail,** with an app password. The first host is a Mac.
- **License: MIT,** as PhotonHTTP. Publishing still needs the owner's approval each time.

This replaces the earlier suggestion of a Unix socket with nothing on the network. Until agents have
tokens (M3), the server keeps refusing other machines unless it is configured otherwise (#0015).
`photonmail serve --config` answers other machines only with TLS, listed names and a token from the
configuration (#0025).

### Open

1. **How approval proves a person is there.** Decided 2026-12-23: a fresh sign-in, see above.
2. **Where credentials live.** Decided 2026-12-23: a file of PhotonMail's own user, see above.
3. **STARTTLS** (before M5; #0013). Facts and a recommendation are in
   [TLS-CLIENT.md](TLS-CLIENT.md). Port 993 for IMAP and 465 for SMTP use TLS from the start, which
   is simpler. iCloud and Microsoft document SMTP only on 587 with STARTTLS. It works on macOS, but
   PhotonHTTP would have to add it.
4. **OAuth** (after M5). App passwords cover personal Gmail, iCloud and Fastmail. Microsoft
   accounts need OAuth.
5. **Local mail storage.** Decided 2026-12-23: none, see above.
6. **How agents connect.** Decided 2026-12-23: over HTTPS, see above.
7. **License.** Decided 2026-12-23: MIT.
8. **Which program hosts it.** Decided 2026-12-23: `photonmail`, see above. Mail and public sites
   should not share a process by default (section 6).
9. **Sharing a mail connection.** Decided 2026-12-23: requests don't share it. They send events
   into the mail system and never wait for it (section 3; #0011). The two
   short locks at the hand-off are approved, and others inside PhotonMail too, if they never block a
   request.

### Later, not planned yet

- **Companies.** A company could run PhotonMail for every employee in its directory, such as LDAP, with IMAP and
  SMTP access granted automatically. Out of scope until the owner has used and refined PhotonMail. Until then,
  don't build for it, but don't tie a person to one mailbox password or to a line in the configuration in a way
  that would rule it out.

## 11. Standards

IMAP: RFC 9051 and 3501, IDLE 2177, UIDPLUS 4315, MOVE 6851, CONDSTORE/QRESYNC 7162. SMTP: RFC 5321,
submission 6409, AUTH 4954, STARTTLS 3207, TLS for mail 8314. Messages: RFC 5322, MIME 2045–2047.
