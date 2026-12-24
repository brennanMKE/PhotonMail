# Release runbook

How to publish a PhotonMail release. The structure follows PhotonHTTP's `docs/RELEASING.md`.

**Status: PhotonMail can't be released yet.** There is no code, GitHub remote, package, Homebrew
formula or website. Steps marked *not set up* say what must be decided or built first, and have no
commands until those exist. **Ask Brennan before creating any of them.** Release work belongs to
milestone M6 in [PLAN.md](PLAN.md).

**Before you start:** publishing needs Brennan's approval for that version. Steps 1 to 5 are local
and can be undone. **From step 6 on, everything is public.**

| | Step | Public? | Ready? |
|---|---|---|---|
| 1 | Check that `main` is ready | | yes |
| 2 | Check the PhotonHTTP version | | needs #0001 |
| 3 | Set the version | | needs #0001 |
| 4 | Test on macOS and Linux | | needs #0003; Linux needs M6 |
| 5 | Build and check the files | | not set up |
| 6 | Push and tag | yes | not set up |
| 7 | Publish the GitHub release | yes | not set up |
| 8 | Update Homebrew | yes | not set up |
| 9 | Update the website | yes | not set up |
| 10 | Check it as a user would, and tell people | | not set up |

The order matters. Homebrew and any website point at the GitHub release, so it has to be complete
before they name the new version.

The commands use these variables. Set them in every new shell:

```bash
export V=0.1.1            # the version being released
export PREV=0.1.0         # the one before it
```

**Choosing the version:** not decided. PhotonHTTP adds 1 to the patch number unless Brennan says
otherwise. Ask whether PhotonMail does the same, and what its first version is.

## 1. Check that `main` is ready

```bash
git status --short --branch
git log --oneline $PREV..main                # leave this out for the first release
grep -lE '^\| \*\*Status\*\* \| (open|in-progress)' issues/[0-9]*.md
```

- Every change for this release is committed.
- Every source file the build needs is tracked: `git status` lists no `??`. PhotonHTTP's 0.1.0 tag
  can't build its own published binaries because one source file was never committed.
- No open issue should block the release. Look at security issues first, then anything that affects
  sending.

**Check for secrets and real mail.** This covers the whole history, because a push publishes all
of it:

```bash
gitleaks git --redact .
git log --all -p --format= | grep -oE '^\+.*' |
  grep -oiE '[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}' | sort -u
```

- `gitleaks` must report no leaks.
- The second command lists every address ever committed. Allowed: domains reserved for examples
  (`example.com`, `example.org`, `example.net` and names ending in `.example`, `.test` or
  `.invalid`), and service names such as `git@github.com` and `noreply@anthropic.com`. Anything
  else needs an explanation.
- Look through the test fixtures yourself. No tool recognizes a real message with its address
  removed.

If something is found, stop. Tell Brennan, and treat a leaked credential as compromised: it has to
be revoked at the provider, not only removed from the repository.

**If the release fixes a security problem,** the pushed commits show how to exploit it. Finish
steps 1 to 5 before pushing, then do the public steps without a break.

## 2. Check the PhotonHTTP version

PhotonMail pins an exact PhotonHTTP version, so its security fixes don't arrive by themselves.

```bash
grep -n -A2 'PhotonHTTP' Package.swift
gh release list --repo brennanMKE/PhotonHTTP --limit 10
gh release view --repo brennanMKE/PhotonHTTP              # notes of the latest
```

- Read the notes of every release newer than the pinned one.
- Move to the newest release if any of them fixes a security problem. Otherwise, staying is fine;
  say why in the release notes.
- PhotonHTTP may change its API in a patch release. After moving, repeat everything from step 1.
- Never release against a branch, a local path or a package in edit mode.

## 3. Set the version

`photonmail --version` prints it (#0001). List here every file that names the version once they
exist, and check that nothing still names the old one:

```bash
git grep -nF "$PREV" -- ':!issues' ':!docs/RELEASING.md'
```

Stage files by name, never with `git add -A`. Commit as `PhotonMail $V`.

## 4. Test on macOS and Linux

```bash
scripts/check.sh          # #0003: builds, runs every test, checks project rules
```

- It must show tests running and passing. Read the output, not only the exit code.
- The send-limit tests from M5 must be among them. A release never goes out with one skipped.
- **Release tests never send real mail.** They use scripted servers and invented addresses, and no
  real credentials may be present in the environment or configuration.
- Linux: build with `scripts/linux/build-static.sh`, then run the commands in [LINUX.md](LINUX.md) on a Linux machine.
  Which machine isn't decided yet.

A timing test that fails on a busy Mac may be rerun alone. If it still fails, stop.

## 5. Build and check the files

*Not set up: there is no build script, and the list of files to publish isn't decided.* When there
is one:

- Build in a clean `git worktree` of the exact commit, so nothing uncommitted can get in.
- `git status --short` in that worktree prints nothing after the build.
- Create `SHA256SUMS`, check it, and run each binary with `--version` on its own platform.
- Unpack every file and look at what is inside: no config, token, ledger, audit log, credential
  file or mail. Run `gitleaks dir --redact` on the unpacked files, and check them for real
  addresses and for local paths such as `/Users/`.
- Install over the previous version on a test machine. Existing roles, the send ledger and the stop
  switch must survive: an upgrade must not reset a limit or turn sending back on.

A problem found here costs nothing. Fix it on `main`, remove the worktree and return to step 1.

## 6. Push and tag

*Not set up: the repository has no remote. Brennan decides whether and where it is published.*

- Get Brennan's approval for this version.
- The tag names exactly the commit that was built in step 5. Compare the two hashes first.
- Push `main`, then an annotated tag. PhotonHTTP uses no `v` prefix.
- Never move, reuse or delete a pushed tag.

## 7. Publish the GitHub release

*Not set up.*

- Create it as a draft, upload every file, count them, and only then publish it.
- In the notes, put security fixes first, saying who is affected and what to do. Name the
  PhotonHTTP version it was built with.
- Say plainly if anything about sending, approval or limits changed.

## 8. Update Homebrew

*Not set up: there is no formula.* If there is one, generate it from `SHA256SUMS`, test the
install, then push the tap. The tap is shared with other projects; change only PhotonMail's file.

## 9. Update the website

*Not set up: there is no website.*

## 10. Check it as a user would, and tell people

- Install it the way the install guide says, on a machine that doesn't build it.
- Run `photonmail --version` and `photonmail check`.
- Tell the PhotonHTTP session about anything its package made harder.
- Updating a running PhotonMail on a home machine or server belongs to that machine's agent. Ask
  through Dumont.

## If something goes wrong after publishing

| Problem | Do this |
|---|---|
| It can send mail it shouldn't, or go past a limit | Tell users to use the stop switch and revoke the app password at once. Mark the last good release as latest, then fix it and release the next version |
| A credential or real mail was published | Tell Brennan at once. Revoke the credential at the provider first; assume it was copied. Then agree how to remove the file |
| A file is missing or damaged | Upload it again. If its contents changed, update `SHA256SUMS` and everything generated from it |
| Any other serious bug | Mark the last good release as latest, then release the next version |
| PhotonHTTP publishes a security fix | Start a release from step 1 with the new version pinned |

Never delete a published release or its tag, because installs may point at it. A leaked secret is
the one case to discuss with Brennan.
