# The send ledger

`SendLedger` in `Outbox` (#0038) counts recipients on disk before anything is sent, holds the limits of
[PLAN.md](PLAN.md) section 5, and has the stop switch. Nothing calls it yet. How the owner approves a
message isn't part of it (#0010).

**If it can't be read, written or understood, nothing is sent.**

## How a message is sent

1. The caller asks for a permit for one exact message: the agent, the account, a hash of the message's
   bytes with its recipient list, the recipients, and the limits of the role as it is now.
2. The ledger checks the switch and all limits. Over a limit means refused, never queued.
3. It writes the record and forces it onto the disk (`F_FULLFSYNC` on macOS). Only then there is a permit.
4. Right before the last step of sending, the caller checks `maySend`. It answers at once, and is `false`
   if sending was stopped or the ledger failed since. Then the message isn't sent.
5. The caller ends the permit as *sent*, *not sent* or *unknown*.

A `SendPermit` can't be copied, and only this module can make one. If it goes out of use without a
result, or the program ends, the message is *unknown*. The same message gets no second permit while the
first is open, or after it ended as *sent* or *unknown*, for 7 days of the ledger's time.

HTTP handlers must never call the ledger, because it waits for the disk.

## What counts

| Limit | From |
|---|---|
| Recipients in a message | The role |
| Recipients of an agent in an hour, and in a day | The role |
| Recipients of an account in a day | The caller, 100 by default. The configuration has no key for it yet |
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
  fails, sending stays stopped. Until #0010 is decided, no code may call it on behalf of anybody else.

## On the disk

`ledger` in a folder of its own, mode 0700, with mode 0600. Each line has its length, its fields and a
SHA-256 checksum that includes the line before. Names are hexadecimal. There are no addresses, subjects
or text.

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
refuses if there is a file already. It is for the owner's setup. The program must not call it when it finds
none, because deleting the file would then reset all limits.

After damage or a deleted file, the owner stops PhotonMail, moves the damaged file away, and creates a new
one. **That gives the whole budget again,** so the owner should look at the audit log first.

## What comes later

- **Approvals and drafts (#0010).** An approval belongs to the same hash of message and recipients. Once it
  is checked and used up, the caller asks for the permit.
- **`SMTP`.** Its `Envelope` will be made from a `SendPermit`, which has the recipients that were counted.
  Its final dot will need `maySend`. Then nothing can be sent without having been counted.
- **`PhotonMail`** makes the hash, writes the audit log, turns `SubmissionResult` into the outcome, and runs
  `run()` in its component.
- **The configuration** needs the ledger's folder and the account's limit.

## Tests

```bash
swift test -j 2 --filter OutboxTests
LEDGER_ROUNDS=1500 swift test -j 2 --filter LedgerModelTests   # longer run, after a change to the ledger
LEDGER_SEED=38 LEDGER_ROUND=7 swift test --filter LedgerModelTests   # repeats one round
```
