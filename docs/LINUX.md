# PhotonMail on Linux

**All tests that exist for Linux run at GitHub for each push,** with glibc, on Ubuntu 24.04 (#0061). **The static program has
never run,** and no mailbox can be connected from Linux yet. The rest comes from reading the code, the SDK's files and
Linux's documentation. [What to run by hand](#to-run-on-a-linux-machine) is at the end.

## Two builds

| | Static | On the Linux machine |
|---|---|---|
| Command | `scripts/linux/build-static.sh` on a Mac | `swift build -c release --product photonmail` |
| Needs | Swift 6.4.3 from swift.org and the SDK `swift-6.4.3-RELEASE_static-linux-0.1.0` | Swift 6.4.3 and OpenSSL 3 (`libssl-dev`) |
| C library | musl 1.2.5, in the program | glibc |
| Runs on | Any distribution, x86_64 or aarch64, about 170 MB (62 to 65 MB without symbols) | The same distribution |
| HTTPS | **No.** Answers only this machine | Yes |
| Tests | Can't be built | Yes |

The script installs nothing and writes only below `.build/linux-x86_64` and `.build/linux-aarch64`. Delete those
folders afterwards: together they take 650 MB.

**Why the static build has no TLS.** PhotonHTTP has TLS on Linux only with its trait `OpenSSL`, which needs the
system's library. PhotonMail passes on its own trait of that name, on by default, and the script turns it off.
`serve` and `check` then refuse a configuration with a certificate, and other machines can't be answered without
one. The SDK does contain BoringSSL, for curl. Whether PhotonHTTP can use that is its issue 0301.

**Why its tests can't be built.** The SDK has neither the module `Testing` nor `XCTest`, and its libraries can't be linked
into a test bundle, which is a shared object.

## What differs from macOS

| What | On Linux | If it fails |
|---|---|---|
| Files and rights | The same calls and checks: owner, mode, no links, on what is open | Refused |
| Access control lists | A POSIX list can't give more than the group bits of the mode, which are checked (acl(5)). **NFSv4, SMB and FUSE: open question 1** | Refused if the mode shows it |
| Locks | The same `flock`. On NFS, Linux needs a file open for writing, so the ledger's folder can't be locked there | Refused: nothing is sent |
| Forcing to the disk | `fsync` for the folder and the file. It also empties the drive's cache, which on macOS needs `F_FULLFSYNC` | Refused. The ledger is then written anew, not only synced again, because Linux may report a failed write only once |
| The ledger's clock | `CLOCK_BOOTTIME`: nobody can set it, and it runs during sleep. macOS: `CLOCK_MONOTONIC_RAW` | Stands still, so limits last longer |
| Boot ID | `/proc/sys/kernel/random/boot_id` | Counts as a new start: time before it doesn't count, so limits last longer |
| Random numbers | `getrandom`, which waits until the system has enough randomness, or `/dev/urandom` on old systems. Seen in the built program | The program ends |
| Trusted certificates | Nothing connects to a mail server yet. PhotonHTTP has no TLS client for Linux ([TLS-CLIENT.md](TLS-CLIENT.md), request 3; its issue 0300), and `MailConnection` refuses a connection without TLS | No mailbox can be connected |
| HTTPS certificate | Native build: the same checks, then OpenSSL. Static build: none | Refused |
| Character sets | musl's `iconv` knows fewer names, see below | The text is marked as guessed |
| Who uses the Unix socket | `SO_PEERCRED` instead of `getpeereid`, in PhotonHTTP | Refused |
| A port that is in use | PhotonHTTP asks first whether it is free. **Open question 2** | Refused |
| Threads | musl gives them 128 KiB of stack; the script asks for 8 MiB | |

### Character sets

- **Names.** musl doesn't know some that macOS does, such as `ks_c_5601-1987` (Korean) and `iso-8859-2:1987`. Such
  text is read as UTF-8 or Windows-1252 and marked as guessed, as every unknown character set is.
- **`char` and `wchar_t`** depend on the machine and are refused. musl compares only letters and digits, so
  `wchar-t` meant the same to it. All spellings are refused now, on every system.
- **CVE-2025-26519.** musl 1.2.5 as released can write beyond the output buffer when it converts EUC-KR to UTF-8, which
  a received message could cause. **The SDK's copy has both corrections:** its machine code has the right limit for
  the first byte (`> 0x45`) and refuses characters longer than 4 bytes. Look again when the SDK changes:

  ```bash
  cd "$(mktemp -d)"
  BIN=~/Library/Developer/Toolchains/swift-6.4.3-RELEASE.xctoolchain/usr/bin
  LIBC=$(find ~/Library/org.swift.swiftpm/swift-sdks/swift-6.4.3-RELEASE_static-linux-0.1.0.artifactbundle -path '*aarch64/usr/lib/libc.a')
  "$BIN/llvm-ar" x "$LIBC" iconv.lo
  "$BIN/llvm-objdump" -dr --no-show-raw-insn iconv.lo | grep -E -A2 'wctomb|#0x45$'
  # Corrected: "cmp w0, #0x4" and "b.hi" after the first wctomb, and "cmp w9, #0x45" and "b.hi".
  ```

## Open questions

1. **Lists that the mode doesn't show.** On NFSv4, SMB and FUSE the server may allow more than the mode says, and
   PhotonMail can't see that. Keep the configuration, the key and `dataFolder` on a local disk.
2. **A second program on the same port.** On macOS, PhotonMail makes sure that no other program can share its port,
   because agents send their tokens there. On Linux, PhotonHTTP 0.1.1 always listens with `SO_REUSEPORT`, whatever
   `allowLocalEndpointReuse` says. A program of the **same user** that also sets it can probably listen there too and
   get some of the connections. Other users can't. PhotonHTTP would need a way to listen without it. Until then, run
   PhotonMail as a user of its own.
   PhotonHTTP confirmed it on Linux on 2026-12-23 (its issue 0299): a second process of the same user got 37 of 200
   connections. **Run PhotonMail as a user of its own there:** processes of other users can't join.
3. **User IDs in containers.** Users that a container doesn't know all appear as 65534 (`nobody`). Don't run
   PhotonMail as that user.
4. **Time namespaces** can shift the ledger's clock ([SEND-LEDGER.md](SEND-LEDGER.md)).

## To run on a Linux machine

Use a user of its own, not root, and no real mailbox.

**1. All tests,** in a clone of this repository, with Swift 6.4.3, `libssl-dev`, `openssl`, `python3` and `procps`:

```bash
scripts/check.sh                                              # must end with "check: passed"
LEDGER_ROUNDS=1500 swift test -j 2 --filter LedgerModelTests
MALFORMED_ROUNDS=20000 swift test -j 2 --filter MalformedMessageTests
```

Run it as a user of its own, never as root, and with `TMPDIR` set to a folder that only this user can write to: below `/tmp` the
checks of files refuse everything, as they should. The first line runs at GitHub too. Not built there: `TLSClientTests`, and the tests in
`ConfiguredServerTests.swift` that need a TLS client, which PhotonHTTP has only on macOS. They cover tokens and names
over HTTPS, a renewed certificate and a changed configuration. Check those by hand with step 4.

**2. The static program,** copied there from `.build/linux-ARCH/out/Products/Release-staticlinux-ARCH/photonmail`:

```bash
./photonmail --version
./photonmail token
./photonmail serve --port 8025 &                              # prints a token
curl -i -H "Authorization: Bearer TOKEN" http://127.0.0.1:8025/mail/status     # 200
curl -i http://127.0.0.1:8025/mail/status                                      # 401
kill -TERM $!; wait $!; echo $?                               # 0
mkdir -m 700 run; ./photonmail serve --socket run/s &
curl -i --unix-socket run/s http://localhost/mail/status                       # 401
sudo -u nobody curl -i --unix-socket run/s http://localhost/mail/status        # can't connect
kill -TERM $!; wait $!; echo $?                               # 0
```

**3. What must be refused.** `c.json` is a configuration without `certificate` and `privateKey`, with
`"address": "127.0.0.1"` and `"dataFolder": "/home/USER/data"`:

```bash
chmod 600 c.json; mkdir -m 700 ~/data; ./photonmail check c.json; echo $?      # 0
setfacl -m u:nobody:rw c.json;  ./photonmail check c.json; echo $?             # 1, others may write
setfacl -b c.json; chmod 600 c.json
setfacl -m u:nobody:rx ~/data;  ./photonmail check c.json; echo $?             # 1, others have access
setfacl -b ~/data; chmod 700 ~/data
# With "certificate" and "privateKey" in "listen", both must say "has no TLS" and end with 1:
./photonmail check c.json; ./photonmail serve --config c.json
```

**4. HTTPS,** with the native build and a configuration with `names` and a certificate:

```bash
.build/release/photonmail serve --config c.json &
curl -i --cacert ca.pem --resolve NAME:PORT:127.0.0.1 -H "Authorization: Bearer TOKEN" https://NAME:PORT/mail/status  # 200
# Without the token: 401. With -k and https://127.0.0.1:PORT: 403. With http://: no answer.
# Replace both files and wait a minute: the new certificate is used. Revoke the token in c.json: 401.
```

**5. Open question 2,** as the same user while `serve --port 8025` runs. "shared" confirms the problem:

```bash
python3 -c 'import socket as s; a=s.socket(); a.setsockopt(s.SOL_SOCKET,s.SO_REUSEPORT,1); a.bind(("127.0.0.1",8025)); a.listen(); print("shared")'
```

**6. Clock and characters in the static program.** No command shows these yet: the ledger isn't connected to `serve`, and
the static build has no tests. The tests in step 1 cover the same code with glibc, but not with musl's `iconv`. Before
the static build handles real mail, its character sets need a test that runs there.
