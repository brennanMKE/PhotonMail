# Passwords of mail accounts

PhotonMail keeps the passwords in the file `passwords` in the [`dataFolder`](CONFIGURATION.md#limits-on-sending). It isn't
encrypted: what protects it is that only PhotonMail's own system user, and root, can read it. **If PhotonMail runs as you,
every program that you start can read the passwords,** also an agent with a shell.

```bash
sudo /Library/PhotonMail/bin/photonmail set-password work --config /private/etc/photonmail/photonmail.json
sudo /Library/PhotonMail/bin/photonmail remove-password work --config /private/etc/photonmail/photonmail.json
```

These are the paths of the [installation on macOS](INSTALL-MACOS.md). Always write the whole path: `sudo photonmail` runs the first program with
this name in your `PATH`, which an agent may have put there.

- `set-password` first shows where the password will be used. Look at that. Then it asks twice, and the terminal doesn't show what you
  type. If standard input isn't a terminal, it reads the password from there, up to the end.
- **Never put a password in the command line.** Other programs can see that, and the shell remembers it. PhotonMail has no option for it.
- It replaces an older password. A running `serve` uses the new one from the next connection on, without a restart.
  After failed logins that can take up to 15 minutes, because PhotonMail then waits longer each time. A restart ends the wait.
- `remove-password` also works for an account that isn't in the configuration any more. An open connection goes on until it ends.
- Only type passwords in a terminal that no agent uses, and only into a `photonmail` that only root can change.

## With an app password for Gmail

Not tried yet. Steps 1 and 2 follow Google's help pages. The server names, the ports and the advice about spaces don't come from
there, so check them if the login fails.

1. Turn on 2-Step Verification for the Google account. Without it there are no app passwords.
2. Open <https://myaccount.google.com/apppasswords>, and make one named PhotonMail. Google doesn't offer it for accounts with
   Advanced Protection, with security keys as the only second step, and for many accounts of companies and schools.
3. Put the account into the configuration. `user` is the whole address:

   ```json
   "work": {
     "address": "you@gmail.com", "user": "you@gmail.com", "recipientsPerDay": 100,
     "imap": {"server": "imap.gmail.com", "port": 993},
     "smtp": {"server": "smtp.gmail.com", "port": 465}
   }
   ```

4. Run `set-password`. **Type the 16 letters without the spaces** that Google shows between them. PhotonMail stores exactly what
   you type.
5. Clear the clipboard, and don't keep the app password anywhere else. You can always make another.

An app password opens the whole mailbox. To take it away, remove it on the same page at Google. Google also revokes all of them when you change
the password of the Google account.

## What a password is stored for

The entry has the name of the account, its user name and the names of both servers. If the configuration later has another server or user name for
the account, the password isn't sent there, and `serve` says so. Run `set-password` again if the change is right. Another port or
address doesn't matter.

## Who may run the commands

**PhotonMail's user**, for example with `sudo -u _photonmail /Library/PhotonMail/bin/photonmail set-password …`. The rules for the configuration and the `dataFolder` are
those of `serve`.

**Root**, with `sudo`. The file then belongs to the owner of the `dataFolder`, who is PhotonMail's user. Because root can write
everywhere, nobody else may have a say in what is changed:

- Every folder above the `dataFolder`, and every folder on the way to the configuration, must belong to root, and only root may write
  there.
- **No link is followed,** not even one of the system. On macOS write `/private/etc` and `/private/var` instead of `/etc` and `/var`, also for
  `dataFolder`.
- The configuration must belong to root or to PhotonMail's user. So a `photonmail.json` in a folder of yours is refused.
- The `dataFolder` may not belong to you, the user who ran `sudo`.

All of this is checked again after you typed the password. What isn't right is never repaired, only refused with a reason.

## The file

One JSON object with nothing else in it. Don't edit it: anything unexpected makes the whole file damaged.

```json
{"version":1,"accounts":[{"account":"work","user":"me","imap":"imap.example.com","smtp":"smtp.example.com","password":"…"}]}
```

- It must be an ordinary file with one name, mode 0600, and belong to the owner of its folder. The folder must have mode 0700. Neither may have an
  access control list that allows anything. Otherwise **no password in it is used.** `serve` and `photonmail check` say why.
- A new file is written as `passwords.new`, forced to the disk and then renamed. After a crash there is the old or the new file. A
  `passwords.new` that was left behind is removed by the next command.
- If it is damaged, remove it and store the passwords again.
- **Backups of the folder have the passwords in them.** Leave it out, or protect the backup as well.

`photonmail check` says for each account whether a password is stored, if it may look: run it as PhotonMail's user.
