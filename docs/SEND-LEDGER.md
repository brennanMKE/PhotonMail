# The send ledger

`SendLedger` in `Outbox` (#0038) counts recipients on disk before anything is sent, holds the limits of
[PLAN.md](PLAN.md) section 5, and has the stop switch. Only the outbox asks it for permits:
[OUTBOX.md](OUTBOX.md).

**If it can't be read, written or understood, nothing is sent.**

## How a message is sent

1. The caller asks for a permit for one exact message: the agent, the account, a hash of the message's
   bytes with its recipient list, the recipients, the limits of the role as it is now, and the command that the
   message came with.
2. The ledger checks the switch and all limits. Over a limit means refused, never queued.
3. It writes the record and forces it onto the disk (`F_FULLFSYNC` on macOS). Only then there is a permit.
4. Right before the last step of sending, the caller checks `maySend`. It answers at once, and is `false`
   if sending was stopped or the ledger failed since. Then the message isn't sent.
5. The caller ends the permit as *sent*, *not sent* or *unknown*.

A `SendPermit` can't be copied, and only this module can make one. If it goes out of use without a
result, or the program ends, the message is *unknown*. The same message gets no second permit while the
first is open, or after it ended as *sent* or *unknown*, for 7 days of the ledger's time.

`refusal(of:)` says whether a message would get a permit now. The outbox asks it before it bothers the owner.
It counts no recipients, but a request over a limit still counts towards the stop switch.

HTTP handlers must never call the ledger, because it waits for the disk.

## The same command again

An agent that hears nothing repeats its command with the same key. That never sends a second message, also not after
a restart or a crash (#0048), although the message would then have another date and so another hash.

**Stored in the ledger, in the same record as the permit:**

| What | Made from |
|---|---|
| The operation's ID | HMAC of the account, the agent and its key. Random without a key |
| A mark of the content | HMAC of that ID and everything the agent gave: recipients, subject, text, message replied to |
| When it was submitted | The date and time. Only shown to the agent |

**The secret for both is a part of the ledger's file too,** in its first line. So the two can't disagree, there is one file to
protect, and there is no moment with a new secret and old records. It is made once, by `SendLedger.create(folder:)`. If the file
is missing, damaged or open to others, there is no secret and nothing is sent. Nothing makes a new one by itself.
Without the secret, the marks tell nobody whether a guess of a message is right. **Don't give the file to anybody**, not even to look for a mistake.

`PhotonMail.serving` reads both with `recall()` before the first request, so that no request waits for the disk. **If that fails, nothing
is sent until PhotonMail is started again,** even if the file is readable later: this run's IDs come from another secret. The same happens if an older run of PhotonMail
still has the ledger at that moment, so let that one end first.
Reading writes nothing, so a full disk stops sending only until there is room.

| The ledger knows, for this ID | The same message | Another message |
|---|---|---|
| Nothing, or older than 7 days of its time | New | New |
| Only *not sent* | New. It needs a new approval, and counts again | Refused |
| *Sent*, *unknown*, or a permit that is still open | Refused, with the first result | Refused |

The ledger decides this itself, before the switch and the limits, so repeating isn't a hit. The list of submissions in memory starts with the same
records and usually answers first.

**What each crash leads to,** in the order in which sending reaches the disk:

| The program ends | On the disk | The same command after the restart |
|---|---|---|
| Before the audit record `allowed`, also while the message waits | Nothing | New. Nobody got it |
| After it, before the permit's record is complete | An `allowed` without a result | New. Nobody got it |
| After the permit, before the final dot | An open permit | `unknown`. Nobody got it, but nobody can tell |
| After the final dot, before the result is on the disk | An open permit | `unknown` |
| After the result, before its audit record | The result | `sent`, `unknown`, or new if it wasn't sent |

Limits of this:

- A new ledger knows no commands. After replacing one, look into the audit log before agents go on.
- An agent or account that gets another name has other IDs, so a repeated command is new.
- A message that never got a permit isn't in the ledger. After a restart, its key can be used for anything.

## What counts

| Limit | From |
|---|---|
| Recipients in a message | The role |
| Recipients of an agent in an hour, and in a day | The role |
| Recipients of an account in a day | `recipientsPerDay` of the account in the [configuration](CONFIGURATION.md). It has no default |
| Recipients of the whole service in a day | 500, fixed in the code |

- To, Cc and Bcc count together. A list with the same address twice is refused, as `SMTP` does too.
- **"Not sent" gives nothing back.** Otherwise an agent could try addresses without end, and a mistake in
  deciding "not sent" would raise the limit.
- Agents and accounts are counted by name. A renamed one starts at zero, but the 500 still hold.
- Use one ledger for the whole service. Two in different folders would each allow 500.

## Time

An hour and a day are sliding windows over the records, in **the ledger's own time**. It is a number of
milliseconds that is stored in the file and only moves forward. It comes from the clock that runs from the
machine's start, also while it sleeps, and that nobody can set. The date and time of day are written down
for the owner to read, but nothing is decided with them.

| Situation | What counts as time |
|---|---|
| PhotonMail runs, or was stopped and started again while the machine stayed on | All of it |
| The machine was started again | Nothing from the last record until the ledger is opened again. Ending in good order writes a last record |

How that is known: each new file has the ID of the machine's current start and a reading of that clock.
With another ID, the ledger's time goes on from where it was.

So the ledger's time is **never faster than real time**. A message counts at least as long as it should,
and no window of real time has more recipients than its limit.

- **While a permit is open it counts in every window,** and the windows start when it ends. Otherwise
  permits collected during one day could be used together with those of the next.
- After a crash, open permits end when the ledger is opened again.

**The price:** a machine that is off at night needs more than a day to get its budget back: 24 hours of
running. It never stays locked, because time goes on while PhotonMail runs.

### What we compared

| Option | Why not |
|---|---|
| Date and time, with the highest one ever seen | A jump forward frees the budget at once. After jumping back, nothing expires until the clock catches up |
| The same, plus the running clock while PhotonMail runs | Better, but after each restart the date has to be believed again |
| Counting per calendar day | Twice the limit around midnight, and the date can be set |
| **Only the running clock, stored** | Chosen. The simplest, and setting the date does nothing |

### What remains possible

- Setting the date does nothing, in either direction.
- Whoever can write to the folder as PhotonMail's user can forge the file or, while PhotonMail is stopped,
  put back an old copy. The checksums notice damage, not forgery. [TRUST.md](TRUST.md), option B, prevents it.
- The same goes for a virtual machine that is set back to an earlier state.
- On Linux, somebody who may start PhotonMail in another time namespace can shift this clock. Linux also
  adjusts its speed a little (up to 0.05%) when it follows a time server.

## The stop switch

- `stop()` holds from the moment it is called, also for messages that have a permit but haven't gone out.
  If it throws, the disk doesn't have it yet: it still holds in this run, and each later call tries again.
- **10 requests over a limit within an hour, from all agents together, turn it on.** One faulty agent can
  stop the others that way. That is intended: somebody should look.
- `resume()` is **only for the owner**. It forgets those requests, but gives no recipients back. If it
  fails, sending stays stopped. Only the page of the server's owner leads to it, after a [fresh sign-in](SIGNING-IN.md#turning-sending-on-again).

## On the disk

`ledger` in a folder of its own, mode 0700, with mode 0600. On macOS neither may have an access control list that allows anything,
whatever it is: that is checked together with the mode, also while PhotonMail runs. Each line has its length, its fields and a
SHA-256 checksum that includes the line before. Names are hexadecimal. There are no addresses, subjects,
text, keys or tokens. The first line has the secret for operation IDs. The limits allow about 4,000 permits in the 7 days, or 5 MB
with the longest names, and a file over 8 MB is refused.

- **Two versions.** `photonmail-ledger-1` had no secret and no commands. It is still read, with all its counts, and written anew with a
  new secret when it is first opened. Messages from before that are only recognized by their bytes. An older PhotonMail refuses a file
  of version 2 as damaged.

- **Locked.** The folder itself is locked, so a second process gets `inUse`.
- **Written anew** when it is opened, after a failure and after 1,000 lines: first `ledger.new`, forced to
  disk, then renamed, then forced again before anything is added. A crash leaves the old or the new file,
  and both have all counts. What is older than 7 days is left out.
- **A last line cut short** comes from a crash, and nobody got a permit for it. It is left out. If only its
  line end is missing, it counts.
- **Any other damage** stops sending, and the file stays as it is. Zeros at the end count as damage, which
  some file systems could leave after a power cut.
- **A cut between lines** can't be told from a file that was never longer. While PhotonMail runs, it knows
  how far it wrote and refuses an older file.
- **Any failure** closes the file. The next call reads it again, so a full disk stops sending until there is
  room.

### A missing ledger

A missing file is an error, never an empty ledger. Only `SendLedger.create(folder:)` makes one, and it
refuses if there is a file already, also a damaged one. **Only the owner's command `photonmail create-ledger` calls it,** and
`scripts/check.sh` fails if anything else does. `serve` must not call it when it finds none, because deleting the file would then
reset all limits. It reports the problem when it starts, and sends nothing until it is started again.

The ledger is in the folder `ledger` in the `dataFolder` of the configuration, because it needs one of its own. `photonmail check`
looks at `dataFolder` only, never at a ledger.

After damage or a deleted file, the owner stops PhotonMail, moves the damaged file away, and runs `create-ledger`. **That gives the whole budget again, and forgets which commands were sent,** so the owner should look at the audit log first.

## What comes later

- **Passwords** (#0010, #0030). `photonmail serve` uses the ledger once an account can be connected (#0049). Until then it only
  opens it when it starts, to report a problem.

## Tests

```bash
swift test -j 2 --filter OutboxTests
LEDGER_ROUNDS=1500 swift test -j 2 --filter LedgerModelTests   # longer run, after a change to the ledger
LEDGER_SEED=38 LEDGER_ROUND=7 swift test --filter LedgerModelTests   # repeats one round
```
