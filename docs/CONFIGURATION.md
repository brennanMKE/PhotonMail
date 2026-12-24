# Configuration

One JSON file says which mail accounts there are, which agents, and what each agent may do.
[example-config.json](example-config.json) is a complete example. `photonmail serve` doesn't read the
file yet.

```bash
photonmail check photonmail.json
```

`check` explains in words what each role can and can't do, and warns about risky roles. Without a path
it reads `photonmail.json` in the current folder. It never changes anything and connects to nothing.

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
- **No secrets.** Passwords and tokens don't belong in this file. A key such as `password` is an error,
  and its value is never shown.
- The file must be an ordinary file, not a symbolic link, and belong to the user that runs PhotonMail.
  Nobody else may write to it or to its folder, not even through an access control list. The folder may
  also belong to root. Folders above it aren't checked.
- It is plain JSON in UTF-8: no comments, no comma after the last value, and whole numbers only. At most
  1 MiB.

## Keys

All five are required. Write `{}` if there are none of a kind.

| Key | Value |
|---|---|
| `version` | `1` |
| `groups` | People by name. Each group is a list of addresses and domains |
| `accounts` | Mail accounts by name |
| `roles` | Roles by name |
| `agents` | Agents by name |

Names are compared byte for byte, so `Support` and `support` are different. `check` warns about names
that look alike, but doesn't notice letters of different scripts, such as Latin and Cyrillic `a`.

**An address** is `"ann@example.com"`. **A domain** is `{"domain": "example.com", "subdomains": false}`,
which means every address there. With `true` it includes the domains below it.

**An account** needs all of these:

| Key | Value |
|---|---|
| `address` | The sender of its mail |
| `user` | The name to log in with |
| `imap`, `smtp` | `{"server": "imap.example.com", "port": 993}`. TLS from the start is needed, so usually 993 and 465 |

**An agent** has `roles`, a list of names. It can have one role for each account.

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

## Warnings

`check` warns about roles that send without approval, to anyone or to a whole domain; that see all mail;
that can search the text of mail, which needs `headers`, `read` and `attachments`; and that can open attachments and send, also when an agent gets
these from two roles. It points out domains where anybody can get an address, such as `gmail.com`, and
shared endings such as `co.uk`. It knows only common ones.

In the file it warns about what is unused, listed twice or spelled almost like something else.
