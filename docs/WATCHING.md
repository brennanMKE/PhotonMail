# Hearing about new mail

How PhotonMail tells an agent that mail arrived (#0053). [API.md](API.md) says how to use it. Nothing here was tried with a
real mail server yet: the tests use scripted servers.

## In short

1. An agent opens the event stream of an account, and sends `watch_folders` with the names of up to 3 folders.
2. PhotonMail opens one connection for each folder that somebody watches, and waits with `IDLE`.
3. When mail arrives, each agent that watches the folder gets one event with references to those messages that its role
   can see. If it can see none of them, nothing happens at all.
4. When nobody watches a folder any more, its connection is closed.

## What an agent hears

| Event | When |
|---|---|
| `watching` | From now on, everything that arrives is told |
| `new_mail` | Messages arrived that the role can see: at most 20 references, newest first, and `omitted` for more of them |
| `search_again` | The mail server rebuilt the folder, so what is new can't be known |
| `watch_ended` | `not_allowed`: the role doesn't include the folder any more. `not_found`: the mail server doesn't open it. `unavailable`: PhotonMail can't write its log |

- **Only references,** no subject and no sender. Less text from strangers reaches a model that didn't ask for it, and the
  agent reads what it wants with `read_headers`.
- **A watch belongs to a token** and ends with the last event stream that uses it. After opening a stream again, the agent has
  to watch again.
- **Also moved and saved messages** are new in the folder where they arrive.

## The role

- **It is checked when the agent would be told,** as it is at that moment, with the same `MessageView` rules as a search.
- **In this order:** decide, write the record `notify`, decide again, tell. If the role changed while the record was written, the
  second look counts. Then the log can say `notify` though nothing was told.
- **No record, no news.** If the log can't be written, the watch ends with `unavailable`, so the agent doesn't believe that nothing
  came.
- **A changed role or a revoked token** ends the watch at once. Even if nobody noticed, nothing that the role doesn't
  allow is told.
- **`watch_folders` needs what a search of the folder needs:** the action `headers`. A folder outside the role is refused, with the same answer
  whether it exists or not.

### Time

If an agent heard at once, it could tell from the time whether hidden mail came with its own. So new messages are
looked at only every 10 seconds, counted from when the folder's connection began to be used, and told 2 seconds after that, however long the look took.

| What still leaks | Why |
|---|---|
| That more than 200 messages came within 10 seconds, or that the mail server took more than 2 seconds for a look | The news comes a round later, or late |
| That something else delayed it by moments, such as another agent's news | They are told one after the other |
| About how much mail arrives in the folder | UIDs have gaps, as in a search ([PLAN.md](PLAN.md) section 4) |
| That another agent watches a folder | `watching` comes sooner, or the account's 5 folders are taken |

## Connections

- **One for each watched folder,** shared by all agents that watch it, and separate from the one for commands: a command would
  interrupt `IDLE`.
- **It can't change anything.** It sends `EXAMINE`, `IDLE`, `NOOP`, `UID SEARCH` and `UID FETCH` with `BODY.PEEK`, after the login.
- **`IDLE` is started again every 9 minutes.** RFC 2177 asks for less than 29. A server without `IDLE`, or that refuses it, is asked with `NOOP`
  every 5 minutes.
- **A lost connection** is tried again after 5 seconds, then twice as long each time, up to 15 minutes. What came meanwhile is told once
  afterwards, because the place in the folder is kept in memory.
- **A refused login** holds back all watching of the account for 1 minute, then longer, up to 15 minutes, and then only one connection
  tries. Commands have their own wait, so a limit on connections doesn't stop them.
- **Agents aren't told about lost connections.** `serve` tells the owner.

| Limit | Value |
|---|---|
| Folders for each agent in an account, with all its tokens | 3 |
| Folders for each account, and so connections | 5, and 1 for commands |
| New connections for watching, for each account | 10 in 5 minutes |
| New connections for commands, for each account | 30 in 5 minutes. After that, commands fail until there is room again |
| Messages looked at in one round | 200; the rest follows in the next |
| References in one event | 20 |

With many agents, the number of connections stays at 5. A sixth folder is refused until another isn't watched any more: the
first come are served. Each agent costs a role check for each message and one line in the log for each event.

**With nobody watching** there is no connection, no timer and no wake-up.

## Gmail

| | |
|---|---|
| Has `IDLE` | Google's [example](https://developers.google.com/workspace/gmail/imap/imap-extensions) of `CAPABILITY` lists it |
| Connections | "Up to 15 email clients at a time per account" ([Google](https://support.google.com/mail/answer/7126229?hl=en)). **Not confirmed:** that a client means one connection. PhotonMail uses 6 at most, and the rest is for the person's phone and mail program |
| Length of a session | About 24 hours, or about 1 hour with OAuth ([Google](https://developers.google.com/workspace/gmail/imap/imap-smtp)). Then PhotonMail connects again |
| How long `IDLE` may last | **Not confirmed.** Google doesn't say. Users reported 10 minutes and more, so PhotonMail takes 9 |

To test with the first real mailbox: how long an `IDLE` lasts, how soon it says that mail came, and what Gmail answers when there are too
many connections.

## What is written

Only the audit log: `watch` when a folder begins to be watched, is refused or ends, and `notify` for each event. They name the agent, the
account and the folder, not the messages. The place in each folder is in memory, and is gone after a restart.

## MCP

MCP's `subscriptions/listen` (2026-07-28) can only say that a list or a resource changed, and PhotonMail has no resources. So `watch_folders` isn't
a tool. An MCP client can use the event stream of REST with the same token, or search again from time to time. Offering
folders as resources would be possible later: a client would then hear that a folder changed, and would search it.
