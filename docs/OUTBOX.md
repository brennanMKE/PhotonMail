# The outbox

`MessageOutbox` in `Outbox` (#0042) holds an agent's message until the owner approved exactly that message,
then sends it once. [PLAN.md](PLAN.md) section 5 has the rules, and [SEND-LEDGER.md](SEND-LEDGER.md) the
limits and the stop switch. `Sources/PhotonMail/Sending` calls it (#0045).

## The way of a message

| Step | What happens | If it fails |
|---|---|---|
| 1. `submit` | `Policy` checks the role as it is now. The message is written out in full, hashed, and read again for the owner's preview. The ledger says whether it could go out now. Audit record | Refused, and nothing is kept |
| 2. Waiting | At most 24 hours, in memory. Skipped if the role needs no approval | Dropped |
| 3. `approve` | Needs an `OwnerProof` for this message and this hash. Audit record | It goes on waiting |
| 4. `send` | Within 15 minutes. The approval is used up first. Then: role, audit record, permit from the ledger, role again | Dropped |
| 5. Before the final dot | `maySend`: stop switch, ledger, role, token and cancellation | Dropped, and the server doesn't get the message |
| 6. After it | The ledger gets *sent*, *not sent* or *unknown*, then the audit log | The message counts as unknown after a crash |

- **One attempt.** After step 4 begins, the message is gone from the outbox, whatever happened. A refused
  one never waits for a better moment.
- **An unknown one is never sent again automatically.** The ledger refuses the same bytes, and the same command, for 7 days.
- **A role without approval** needs its list of recipients. It must need none at both ends: if the role
  needs one by the time of sending, the message is dropped. If it stops needing one, a waiting message
  still waits.
- **A restart drops every message** and sends none.

## Who may approve

Only the person whose account it is, with a fresh sign-in at their identity provider for exactly this message (#0055).
[SIGNING-IN.md](SIGNING-IN.md#approving-a-message) describes it for them. In the code:

1. `PeoplePages` shows the whole preview, and below it a button that has the hash.
2. `PeopleDirectory` opens a question for this person, with a random mark, in memory only. If one about something else is open, both are
   cancelled and nobody is sent anywhere, also not for 10 minutes after that. The same one again replaces the first.
   `FreshSignIn` then sends the person to the provider. The ID and the hash of the message, the mark, and the time, are in the signed cookie
   of this sign-in. When they come back, `CallbackGate` first makes sure that the provider's answer was never seen before. PhotonHTTP checks
   the provider's token, and that it is the same person in the same session.
3. The request only puts the `FreshSignIn` into a queue. It waits for nothing.
4. `OwnerDecisions`, one task, closes the question before anything else, and checks in this order: the person has this account now; the
   message waits, with this hash; its question was still open; the sign-in came after the question, isn't in the future and wasn't known
   before; it wasn't used before, which is then forced to the disk in the file `approvals`; the person still has the account.
5. It makes the `OwnerProof` and calls `approve`, which writes the audit record with the person and checks again.

If anything is in doubt, nothing is approved, and the message goes on waiting. **After a crash between 4 and 5 the sign-in is used and nothing
was approved.** The other way round can't happen.

**`OwnerDecisions` is the only place that makes an `OwnerProof`, and the only one that calls `SendLedger.resume()`.** Only `FreshSignIn.swift`
touches what PhotonHTTP says about approvals. `scripts/check_rules.py` fails if there is a second place. No agent, request with an agent's token,
timer, setting or command leads there, and there is no hook for tests.

`items()` and `reject()` are for people too. They can't send anything, but show what agents wrote, so the pages show each person only their own.

## The hash

SHA-256 over the sender, the number of recipients, each recipient in order, and the message's bytes. Each
part has its length in front, so two different messages can't give the same input. `FinalMessage` always
computes it from its own bytes. The approval, the ledger and the audit log use the same one.

## What the owner sees

`MessagePreview` is read back from the final bytes with PhotonMail's own parser, not taken from what the
agent submitted. Bcc is what the envelope has and To and Cc don't. If anything is doubtful, or doesn't fit
the envelope, the message is refused.

| Warning | Meaning |
|---|---|
| `answersGoTo` | Answers to this message go to another address than the sender's |
| `replyGoesTo` | This reply goes to somebody only because the other message's `Reply-To` says so, or who wasn't part of it |
| `replyIsUncertain` | The addresses of the message it answers can't be read |
| `hiddenCharacters` | The text has characters that can't be seen or change its order |

The text and names come from an agent. Whoever shows them must make hidden characters visible.

## Only this way into `SMTP`

`MessageDelivery` in `SMTP` is the only thing that other modules can use to send. It takes an
`ApprovedMessage`, which only the outbox can make, after all checks and with a permit. Its content can be
taken once, so a second connection can't send it again.

`SMTP` imports `Outbox`, never the reverse. The outbox knows only the protocol `MessageSender`.

## Who calls it

- **Submitting.** The worker of the account takes `submit_message` and `submit_reply` from the hand-off, so no request waits.
  It looks up the message that a reply answers, and makes the stamp: `Message-ID` and boundary from a hash of the operation's
  ID, and the time of the first try. A repeated command finds the first message in `Submissions`, which starts with what the
  ledger knows. If it isn't there, the ledger refuses it ([SEND-LEDGER.md](SEND-LEDGER.md)).
- **Sending.** `Sender` is one task for the service. It sends one message at a time for each account, the oldest first. It
  opens the connection before it calls `send`. If that fails, or takes 30 seconds, it tries again after 10 seconds, then 20,
  40, 80 and 120, until the message expires.
  After a refused login the next message waits 1 minute, then twice as long each time, up to 15 minutes, because mail services lock
  accounts that try a wrong password too often. A server that breaks off or turns the connection away also holds back the next message.
  The password is asked for before each connection. Why an account can't send is reported to the owner, once until it changes.
- **`Submission.report`** tells what became of a message: `ready` at most once, and exactly one ending. `Submissions` keeps
  the state for the agent, without any part of the message.
- **What an agent is told:** the state, and the answer to a refusal by its own role. Not why the ledger, the log or the owner
  stopped a message. One that is turned down is `not_sent`, and an approved one goes on as `ready`, `sending` and `sent`.
- **Shutting down.** No new message is started once the server drains, and connections that aren't open yet are given up. A
  message on its way has 10 seconds to get its result. Then it is broken off, and the result is written down as it is, often
  *unknown*. The ledger and the audit log stop after that.
  PhotonHTTP cancels its components as soon as the last connection is closed, so the sender, the ledger and the audit log aren't part of
  PhotonMail's component. The program runs its server inside `MailBackground.run`, which `PhotonMail.serving` returns; `serve --config`
  does it through `ConfiguredMail.run` (#0049).

## Limits in memory

| | All agents | One agent |
|---|---:|---:|
| Messages | 50 | 10 |
| Finished bytes | 100 MB | 30 MB |

A place is taken before the message is written out and freed when it is gone. Previews need about the same
memory again. Times are measured with the ledger's clock, which nobody can set.

## For whoever calls it

- Never call it from an HTTP handler, because it waits for the disk.
- `authorize` must say what the token may do **now**, and answer at once. It is asked at each step.
- The sender's address (`From`) must come from the account's configuration. The outbox doesn't check it.
- Give each `Submission` its command, with an ID and a mark made with the ledger's secret. That is how a repeated
  command is recognized. Make the `MessageStamp` from the operation's ID too.
- Open the connection first, then call `send`. Otherwise an unreachable server uses up the approval.
- Call `removeExpired()` now and then. The agents hear of it through `report`.
- A request over a limit counts towards the stop switch when it is submitted too.

## Tests

```bash
swift test -j 2 --filter OutboxTests
swift test -j 2 --filter MessageDeliveryTests                        # together with SMTP
OUTBOX_ROUNDS=3000 swift test -j 2 --filter OutboxModelTests         # longer run, about a minute
OUTBOX_SEED=42 OUTBOX_ROUND=7 swift test --filter OutboxModelTests   # repeats one round
```
