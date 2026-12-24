# Benchmarks

```bash
swift run -c release MailBench                  # everything, about a minute
swift run -c release MailBench parse contention # only these
```

| Name | Measures |
|---|---|
| `parse` | Reading lines and blocks, headers, addresses and base64, from memory |
| `reply` | Writing the largest replies as JSON, whole and one piece |
| `middleware` | A request that isn't PhotonMail's, with and without PhotonMail in the chain |
| `contention` | The account queue and result store with 16 and 64 connections, kept alive and closed after each request |
| `together` | Requests while other tasks parse mail |

- **Quiet machine only.** The first line prints the load average. Don't record a run that started above
  about a quarter of the number of cores, and don't run benchmarks beside a build.
- Benchmarks aren't part of `scripts/check.sh`. What a test can count, such as round trips, bytes
  and wake-ups, is checked there instead (`docs/PLAN.md` section 7).
- Over loopback the client runs in the same process, so CPU and threads include it. Compare rows
  with each other, not with other programs.
- Allocations are counted on macOS only, for the whole process.
- Record results in a file named after the date, with the commit.
