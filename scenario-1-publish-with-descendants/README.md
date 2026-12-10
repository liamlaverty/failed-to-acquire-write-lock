# Scenario 1: "Publish with descendants" locks out every other editor

This scenario reproduces `Failed to acquire write lock for id: -333` ([#14195](https://github.com/umbraco/Umbraco-CMS/issues/14195)) on a default Umbraco 17.8.3 site, with **no custom code running**. One editor publishes a branch with its descendants, and every other editor's save fails while that publish runs.

## What happens

1. At start-up, the site creates its demo content: a site of N pages, each with one pending (unpublished) edit, and a second editor account. That's the only purpose of `site/WriteLockLookKitDemo.cs`, and it adds no runtime behaviour.
2. Editor A opens "WriteLockLookKit Demo Site" and chooses **Publish with descendants**. Umbraco publishes the whole branch in **one transaction**, holding the content lock (X on the `umbracoLock` row -333) from start to finish.
3. Editor B saves an unrelated page in another site. The save waits 5 seconds for the lock, then fails with **`Failed to acquire write lock for id: -333.`**
4. Once the publish has finished, editor B saves again, and it succeeds.

The work inside the lock grows in a straight line with the number of pages and properties in the branch. So the bigger the branch, the longer the lock is held, and the more saves fail (see [CLAUDE-REPORT.md](../CLAUDE-REPORT.md), section 6).

## Run it

You need Docker with Compose. The first run builds two images and pulls Microsoft's SQL Server and Playwright images, which takes several minutes.

```bash
./run.sh            # the issue: A publishes with descendants while B saves
./run.sh control    # the control: B saves with no publish running
SEED_PAGES=2000 ./run.sh   # a bigger branch (use this on fast hardware)
WRITE_TIMEOUT=20 ./run.sh  # the write-lock timeout, in seconds (Umbraco's default is 5)
```

Each run starts from a clean database and writes `results/<timestamp>-<mode>/report.md`, with:
- the verdict;
- what each save returned;
- which session held the lock while B waited (SQL Server DMVs);
- the errors from the site's log;
- screenshots.

Set `KEEP=1` to leave the containers running. The accounts (`demo-look-kit-write-lock-editor-a@…`, `…-editor-b@…`, `…-reader-c@…`) and the password (`DEMO_ONLY_Password_1!`) are fixed in `run.sh` and are **for this local demonstration only. Never reuse them, or this pattern, anywhere else.** The containers share an internal Docker network and need no internet access at run time.

**Branch size and hardware.** The failure needs the publish to hold the lock for more than 5 seconds.
- **On an Apple-silicon Mac**, where SQL Server's x86 image runs under Rosetta emulation, the default of 600 pages is well over that (about 17 ms per page).
- **On native, faster hardware**, each page costs less, so use a bigger branch (`SEED_PAGES`). The mechanism is the same, only the threshold moves.

## Expected result

- `./run.sh`: **REPRODUCED**. Editor B: HTTP 500 after about 5–7 s during the publish, with "Failed to acquire write lock for id: -333." in the log; the DMVs show the publish's session holding X on -333 with B waiting; after the publish, HTTP 200.
- `./run.sh control`: **CONTROL OK**. Editor B's save returns HTTP 200.

## Readers, and the write timeout

Every issue run also measures **readers** while the publish runs:
- a third back-office session, reader C (its own demo user), reads the content tree and an uncached page once a second;
- anonymous public requests read pages through the Delivery API every 250 ms: one warm page, and pages never requested before, inside and outside the published branch (200 pages are seeded in the other site for this).

The report shows each reader's latency before, during and after the publish. Measured with 600 pages:

| Write timeout | Editor B's save during the publish | Back-office reads during the publish (p50 / max) | Public reads (p50 / max) |
|---|---|---|---|
| 5 s (default) | HTTP 500 after 6.8 s (-333) | 1.3 s / 9.3 s | 2 ms / 2.2 s |
| 20 s | HTTP 200 after 12.3 s | 1.8 s / 10.8 s | 2 ms / 2.5 s |
| 60 s | HTTP 200 after 12.8 s | 1.2–2.2 s / 11.2 s | 3 ms / 2.7 s |

- **A longer write timeout turns the failure into a wait** that lasts as long as the publish holds the lock.
- **The back office stalls either way, and for longer with a longer timeout.** A new read request queues behind a waiting save, because SQL Server grants lock requests in order, so content-tree and editor reads wait 9–11 s. Their median during the publish is over a second.
- **The public site takes no content lock.** Its median stays at 2–3 ms. The occasional pauses of up to about 2.5 s also hit the warm page, so they come from the busy server, not from lock waits.

See [CLAUDE-REPORT.md](../CLAUDE-REPORT.md), section 3.1, for the mechanism and a measured fix (publishing in batches).

---

*Written with Claude (Anthropic).*
