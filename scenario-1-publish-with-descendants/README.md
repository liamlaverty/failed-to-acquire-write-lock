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
```

Each run starts from a clean database and writes `results/<timestamp>-<mode>/report.md`, with:
- the verdict;
- what each save returned;
- which session held the lock while B waited (SQL Server DMVs);
- the errors from the site's log;
- screenshots.

Set `KEEP=1` to leave the containers running. The accounts (`demo-look-kit-write-lock-editor-a@…`, `…-editor-b@…`) and the password (`DEMO_ONLY_Password_1!`) are fixed in `run.sh` and are **for this local demonstration only. Never reuse them, or this pattern, anywhere else.** The three containers share an internal Docker network and need no internet access at run time.

**Branch size and hardware.** The failure needs the publish to hold the lock for more than 5 seconds.
- **On an Apple-silicon Mac**, where SQL Server's x86 image runs under Rosetta emulation, the default of 600 pages is well over that (about 17 ms per page).
- **On native, faster hardware**, each page costs less, so use a bigger branch (`SEED_PAGES`). The mechanism is the same, only the threshold moves.

## Expected result

- `./run.sh`: **REPRODUCED**. Editor B: HTTP 500 after about 5–7 s during the publish, with "Failed to acquire write lock for id: -333." in the log; the DMVs show the publish's session holding X on -333 with B waiting; after the publish, HTTP 200.
- `./run.sh control`: **CONTROL OK**. Editor B's save returns HTTP 200.

See [CLAUDE-REPORT.md](../CLAUDE-REPORT.md), section 3.1, for the mechanism and a measured fix (publishing in batches).

---

*Written with Claude (Anthropic).*
