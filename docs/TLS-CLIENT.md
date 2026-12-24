# TLS client connections for mail

Report of the spike in #0013, 2026-12-23. PhotonHTTP 0.1.1, macOS 27.0, Swift 6.4.4. No mail server
was contacted.

## Conclusions

1. **M2 can use PhotonHTTP's TLS client on macOS.** It refuses a certificate the system doesn't
   trust. TLS 1.2 is the lowest version it offers.
2. **Host names:** Network.framework refuses a certificate for another name when we supply the test
   CA ourselves. PhotonHTTP has no way to supply a CA, so the same can't yet be tested through
   `TCPTransport`. Since #0049 `TLSMailConnector` therefore also compares the certificate's names with the server's itself, before
   anything is sent, and that is tested. The system's own check of the name still isn't (request 1).
3. **Mail code must pass `alpn: []`**, because the default offers `http/1.1`. It must never set
   `pinnedCertificate`, which turns off the trust and name checks.
4. **STARTTLS works on macOS** with a Network.framework framer, including the certificate checks.
   PhotonHTTP has no API for it (request 2). On Linux, OpenSSL allows it, but nothing is built.
5. **iCloud and Microsoft document SMTP only on port 587 with STARTTLS.** Gmail and Fastmail also
   offer 465. All four offer IMAP on 993 with TLS from the start.
6. **Linux has no TLS client that mail can use.** PhotonHTTP has most of the parts, inside its ACME
   target.

**Recommendation for decision 3** (the owner decides): support STARTTLS for SMTP only, because
sending from iCloud needs it. Prefer 465 where the provider documents it, and never use STARTTLS for
IMAP. Always require the upgrade: if it is missing or fails, close the connection. M2 needs only port
993, so the work can wait until M5.

## Evidence

"Test" is `Tests/MailTransportTests/TLSClientTests.swift`, run by `scripts/check.sh`. "Probe" is
`scripts/tls-probe.swift`, which uses Network.framework directly, is run by hand and isn't part of
the package. "Source" was read, not run.

| Question | Result | Shown by |
|---|---|---|
| Is an untrusted certificate refused with no pin? | Yes. The same servers accept a pinned client, so the refusal is about trust | Test |
| Does a pin skip the name check? | Yes: a client for `mail.example.com` accepts a pinned certificate for `other.example.com` | Test |
| Is ALPN offered? | Not with `alpn: []`; `http/1.1` by default. Read from the client's first TLS message | Test |
| Which versions are offered? | TLS 1.3 and 1.2 only. A lower minimum is an error | Test |
| Is a wrong host name refused when the CA is trusted? | Yes: "certificate name does not match input" (-67602). The right name connects | Probe 1, 2 |
| Which name is checked? | `serverName`; if unset, the host connected to | Probe 1, 3 |
| Can TLS be added to an open connection on macOS? | Yes, and a wrong name is refused there too | Probe 6, 7 |
| Is a wrong name refused by the system's own trust evaluation, which PhotonHTTP uses? | Not shown. An untrusted CA is refused first, with the same error (-9813) for both names | Probe 4, 5 |

**Host names.** In the probe, the connection's trust object already held the host name before our code
touched it, and Apple's header says `sec_protocol_options_set_tls_server_name` sets the name "used
when verifying the peer's certificate". So the system's own evaluation very likely checks it. That is
an inference: showing it needs a CA the system trusts, or request 1.

**`TestIdentity` from another package.** Source: it finds its folder with `#filePath`, so here it would
run PhotonHTTP's script and write into `.build/checkouts/PhotonHTTP/.test-identity`. That would
probably work until the checkout is replaced, but it changes a dependency's folder and has no CA. We
didn't run it. `scripts/make-test-ca.sh` replaces it.

**STARTTLS on macOS.** `nw_framer_prepend_application_protocol` exists for this: its header gives
"adding a security protocol, like TLS, above a framer once that framer completes its initial
handshake" as the example. The framer must run the cleartext part itself, *before* the connection
is ready. An ordinary connection that is already in use, such as a `TCPTransport`, can't be upgraded
this way. The probe covers one short exchange, not a full SMTP greeting, split input or hostile input.

**STARTTLS on Linux.** Source: `TLSClientSession` in PhotonHTTP's
`Sources/ACME/OpenSSLACMETransport.swift` runs OpenSSL over an already open `BSDSocketTransport`, so
TLS can start at any point. Not run: there is no Linux system or container here.

**A connection that stalls.** Source: `TCPConfiguration.connectionTimeout` sets the TCP limit, and the
client has no separate TLS handshake limit. Cancelling `connect` stops the attempt, so M2 should put
its own deadline around it.

## Provider ports

Official pages, all read 2026-12-23. "No date" means the page shows none.

| Provider | IMAP | SMTP | Source |
|---|---|---|---|
| iCloud | 993, TLS | **587 only**. "SSL Required: Yes"; if that fails, "try using TLS or STARTTLS instead" | [Apple 102525](https://support.apple.com/en-us/102525), 2026-02-03 |
| Gmail | 993, TLS | 465 with TLS, or 587 with STARTTLS | [Google](https://developers.google.com/workspace/gmail/imap/imap-smtp), no date |
| Fastmail | 993, TLS | 465 with TLS; 587 if the client supports only STARTTLS | [Fastmail](https://www.fastmail.com/help/articles/1500000278342), no date |
| Outlook.com | 993, TLS, OAuth | **587 only**, STARTTLS, OAuth | [Microsoft support](https://support.microsoft.com/en-us/office/pop-imap-and-smtp-settings-for-outlook-com-d088b986-291d-42b8-9564-9c414e2aa040), no date |
| Microsoft 365 | Not checked | **587**, or 25; tells users that devices defaulting to 465 won't work | [Microsoft Learn](https://learn.microsoft.com/en-us/exchange/mail-flow-best-practices/how-to-set-up-a-multifunction-device-or-application-to-send-email-using-microsoft-365-or-office-365), 2026-10-05 |

Apple's wording doesn't say outright that 587 needs STARTTLS. That is the usual meaning of the port,
and we didn't connect to confirm it or to see whether 465 answers.

[RFC 8314](https://www.rfc-editor.org/rfc/rfc8314.txt) (January 2018) asks clients to support both 465
and 587 during a transition, and says they are about equally secure if TLS is required before
submission.

## What Linux lacks for M6

From source at 0.1.1:

- `TCPTransport` and `TLSClientConfiguration` exist only where Network.framework does.
- `TLSSocketTransport`, the Linux TLS transport, is for servers only.
- `BSDSocketTransport.connect` takes numeric addresses only. The ACME target resolves names with
  `getaddrinfo`, which blocks its thread.
- `TLSClientSession` in the ACME target does check trust and host names and requires TLS 1.2, but it is
  internal, always offers `http/1.1` and trusts only the CAs it is given, not the system's.
- `TLSClientTests.swift` uses the macOS transports and needs a Linux version.

## Making the test certificates

`scripts/make-test-ca.sh` works with LibreSSL 3.3.6 (`/usr/bin/openssl`) and OpenSSL 4.1.1. Two
LibreSSL limits matter:

- `req` silently ignores `-subj` when the config has `prompt = no`. Both server certificates got the
  CA's name until each had its own config.
- `x509 -req` has no `-copy_extensions`, so host names must come from `-extfile`.

## Requests for PhotonHTTP

Sent on 2026-12-23. New API needs the owner's agreement there.

1. **Trust anchors from the caller** (before M2 sends a password). Add
   `TLSClientConfiguration.trustAnchors: [[UInt8]]` (DER), empty by default, which means system trust.
   When set, evaluate the connection's own trust object with only those anchors, as
   `AnchoredTrustDelegate` does, and keep its host name policy. Setting both this and
   `pinnedCertificate` should be an error. Please test that a certificate for another host is refused,
   with `serverName` set and unset.
2. **STARTTLS for clients** (before M5, if the owner agrees). A `connect` variant that runs a
   caller's bounded cleartext exchange, then starts TLS on the same connection and returns only after
   the handshake and certificate checks. It must have a deadline, fail if the exchange fails, and
   refuse any bytes that arrive after the server's go-ahead and before TLS, so injected cleartext is
   never read as protected data. The framer method is in `scripts/tls-probe.swift`.
3. **A TLS client on Linux** (before M6). Client TLS over OpenSSL with system roots or the caller's
   anchors, host name checks, optional ALPN and STARTTLS, plus name lookup that doesn't block a pool
   thread. `TLSClientSession` is a starting point.
4. **A distinct certificate error** (useful, not blocking). `TransportError.failed(code: -9813)` doesn't
   tell the owner that a certificate was refused.
5. **Documentation.** `TLSClientConfiguration` is described as for "tests and tools". Please say
   whether production clients may rely on its default checks, and warn that a pin replaces them.
