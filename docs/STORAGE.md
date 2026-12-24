# What is stored, and what IDLE is for

Options for #0014, prepared 2026-12-23. **Decided by the owner on 2026-12-23: option 1,** and agents are told about
new mail, with IDLE while one is listening ([PLAN.md](PLAN.md) section 10, #0053). The rest is the reasoning from before.

**Question.** Does PhotonMail keep mail between requests, and does it hold a connection open to hear
about new mail?

**Recommendation: option 1.** Keep no received mail on disk. Leave IDLE and CONDSTORE/QRESYNC out of
M2: connect when an agent asks, reuse the connection for about 5 minutes, then log out. Later, if
agents need to wait for new mail, use IDLE only while one is waiting.

**Main cost.** The first request after a quiet period needs about 7 round trips instead of none, and
"who is waiting for my reply?" can't be answered cheaply.

Marks: **[D]** documented, **[J]** our judgement or estimate, **[T]** test before relying on it.

## The options

| | 1. No mail stored | 2. Header index | 3. Full encrypted cache |
|---|---|---|---|
| On disk | Ledger, drafts, audit log, config | Plus headers, flags, UIDs and sync position for chosen folders | Plus message text, perhaps attachments, and a search index |
| In memory between requests | Finished results for a limited time; an open connection for a few minutes | Plus parts of the index | The same as 2 |
| IDLE in M2 | No | Useful, not required: it can sync when asked | Useful, not required: MailBroker polls |
| CONDSTORE/QRESYNC in M2 | No | Yes: CONDSTORE first | Yes |
| Reconnect in M2 | On demand; a failed read is tried once more | Background loop with growing delays | The same as 2 |
| Instead of sync | Ask the server, using its search | — | — |
| Idle connections held | 0 | 0, or 1 per watched folder with IDLE | The same as 2 |
| First request after a quiet period | About 7 round trips | 0 if slightly old data is fine; about 6 to be current | The same as 2 |
| Listing 50 messages | 25–75 KB from the server | 0 from the server, once synced | The same as 2 |
| First fill, 10,000 messages | None | 5–15 MB | Often hundreds of MB |
| Search | On the server; needs a connection | Headers locally, text on the server | All local, also offline |
| Reply tracking | No, or slow | **Yes** | Yes |
| If the disk or backup is stolen | Drafts and the log are exposed | Plus who you write to, about what and when | Plus the mail itself |
| Extra work | None | Sync, deletions, UIDVALIDITY changes, migrations | The same, plus encryption, key storage and a search engine |

Drafts and the audit log hold private text under every option, so they need a limit on how long they
are kept. Finished results are never written to disk.

**How the numbers were made [J].** Round trips: 3 for TCP, TLS and the server's greeting, then login,
`EXAMINE`, `UID SEARCH` and `UID FETCH`. Name lookup and an extra `CAPABILITY` can add to that. On a
50 ms link that is about 0.35 seconds plus the provider's login time, which may be the larger part [T].
On a connection still open it is 2 or 3. Headers and structure are taken as 0.5–1.5 KB per message.
#0012 replaces these estimates with measurements.

## The IMAP limits

- **One folder per connection.** "Only one mailbox can be selected at a time" [D1], and IDLE reports
  on the selected one, so each watched folder needs another connection [D2]. NOTIFY (RFC 5465) lifts
  this, but don't count on providers having it [T].
- **No other command during IDLE.** The client must send `DONE` first [D3]. An agent's request would
  interrupt IDLE or need a second connection.
- **Restart at least every 29 minutes,** or the server may log the client off [D3]. That is about 50
  restarts a day for each folder.
- **Providers cap connections per account.** Gmail allows 15 email clients at a time and reports "Too
  many simultaneous connections" beyond that [D4]. Your phone and mail app share it. We found no
  official number for iCloud or Fastmail.
- **Gmail ends IMAP sessions after about 24 hours** [D5] and limits IMAP downloads to 2,500 MB a day
  on Workspace accounts [D6]. The second matters only for option 3.
- **An idle connection is safe for a while without IDLE.** A server's timeout after login must be at
  least 30 minutes [D1], so holding one for 5 minutes needs no extra traffic.
- **IDLE and sync are optional extensions** in IMAP4rev1. Gmail's documentation shows IDLE [D7]. The
  client must check what each server offers.

## Can agents wait for new mail?

They could: each agent has an event stream, so a "wait for mail" command fits the design. It is the only
use for IDLE without a cache.

| | Cost | Fits |
|---|---|---|
| a. Not at all; the agent asks again | One request each time | M2 and M3 |
| b. Only while an agent waits | One connection per folder while it waits, with a limit | After M3 |
| c. Always | One connection per folder, day and night | Options 2 and 3 |

**Recommended: a now, b later if you want it.** With b, nothing is stored: PhotonMail notes the
folder's `UIDNEXT` when the wait starts, and fetches headers from there when IDLE reports something.
It must check the agent's role before saying anything arrived. Otherwise the event reveals mail the
role can't see. Mail that arrives while nobody waits is found by the next search.

## Why not a cache now

- PhotonMail's job is to act on mail safely. MailBroker already has the encrypted cache and reply
  tracking.
- Stored mail is a new thing to protect, before #0010 has settled how. Under option A in
  [TRUST.md](TRUST.md), an agent could read the file, and a key kept beside it wouldn't help.
- Access checks stay simple: each answer comes from the server and is checked against the role. A
  cache must also keep up with deleted mail.

**The best argument against this:** reply tracking is MailBroker's best feature, agents ask the same
things again and again, and each answer costs the provider's delay. If sync is added later, M2's client
grows a second way of working.

**If you want reply tracking, choose option 2, not 3.** MailBroker's rules for it use only headers:
sender, recipients, dates, thread links and the marks of automated mail. The message text isn't needed.
Adding option 2 later is possible without redoing M2 if messages are always named by account, folder,
UIDVALIDITY and UID, as the plan says [J].

## What changes in the plan

| Where | Option 1 | Options 2 and 3 |
|---|---|---|
| Section 7 | "Sleep when idle" becomes "close idle connections"; "sync changes only" goes | As now |
| Section 8 | Drop "keep a connection open with IDLE" | As now |
| M2 in section 9 | "TLS, login, folders, search, partial fetch, connect on demand, close when idle" | Add IDLE, CONDSTORE, a store and its tests; 3 also needs encryption |
| M3 | Nothing | Answers from the store pass the same role checks |
| After M3 | Perhaps "wait for mail" with IDLE | Reply tracking |
| #0012 | Count connections held (goal: 0 when quiet) and round trips for a first request | Add sync cost and store size |

M2 still needs UIDVALIDITY checks under every option, so that a message reference never points at the
wrong message after a folder is rebuilt.

## To test first

Against a real account, by the owner, since agents never connect to one:

1. Time from connecting to the first answer. If login takes seconds, hold the connection longer.
2. What `CAPABILITY` lists after login for your provider: IDLE, CONDSTORE, QRESYNC, NOTIFY.
3. Whether frequent logins are slowed down or refused.

## Sources

- D1 [RFC 9051](https://www.rfc-editor.org/rfc/rfc9051.html), sections 5.4 and 6.3.2
- D2 [RFC 5465](https://www.rfc-editor.org/rfc/rfc5465.html), section 1
- D3 [RFC 2177](https://www.rfc-editor.org/rfc/rfc2177.html); sync is [RFC 7162](https://www.rfc-editor.org/rfc/rfc7162.html)
- D4 [Gmail in other email clients](https://support.google.com/mail/answer/7126229?hl=en)
- D5 [Gmail IMAP and SMTP](https://developers.google.com/workspace/gmail/imap/imap-smtp)
- D6 [Gmail bandwidth limits](https://support.google.com/a/answer/1071518?hl=en)
- D7 [Gmail IMAP extensions](https://developers.google.com/workspace/gmail/imap/imap-extensions)
- MailBroker's `docs/design.md`: Storage, Sync and Thread status
