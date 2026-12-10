# Scenario 2: an abandoned transaction ("sleeping session")

This scenario reproduces `Failed to acquire write lock for id: -333` ([#14195](https://github.com/umbraco/Umbraco-CMS/issues/14195)) on a default Umbraco 17.8.3 site, through one plausible piece of extension code. Editor A's save leaves a SQL Server session **sleeping with an open transaction** that holds the content lock. Every save after that, by anyone, fails with -333 until the session is killed.

## What happens

1. The site has one package-style `ContentSavingNotification` handler (`site/WriteLockLookKitDemo.cs`). It starts background work that opens a scope **without** suppressing execution-context flow.
2. Editor A saves a page. The background work's scope lands on the save's ambient scope stack, so `Scope.Dispose` throws "…being disposed is not the Ambient Scope…" **before** it ends the save's transaction. Editor A sees "Unknown error".
3. SQL Server now shows a `sleeping` session with an open transaction, holding X on the `umbracoLock` row -333.
4. Editor B saves an unrelated page in another site. It waits 5 seconds, then fails with **`Failed to acquire write lock for id: -333.`**
5. `KILL` the sleeping session, and editor B's save succeeds.

In real code this is a race, which the handler wins about 40–85 % of the time. The demo handler waits until its background work has opened its scope, so the outcome is the same on every run. **This handler is demonstration code, not a recommended pattern.** A real handler should suppress flow around background work, or do that work in a "-ed" handler (`Saved`, `Published`).

## Run it

You need Docker with Compose. The first run builds two images and pulls Microsoft's SQL Server and Playwright images, which takes several minutes.

```bash
./run.sh            # the issue: handler on
./run.sh control    # the control: same site and steps, handler off
```

Each run starts from a clean database and writes `results/<timestamp>-<mode>/report.md`, with:
- the verdict;
- what each save returned;
- which session held the lock at each step (SQL Server DMVs);
- the errors from the site's log;
- screenshots.

Set `KEEP=1` to leave the containers running. The accounts (`demo-look-kit-write-lock-editor-a@…`, `…-editor-b@…`) and the password (`DEMO_ONLY_Password_1!`) are fixed in `run.sh` and are **for this local demonstration only. Never reuse them, or this pattern, anywhere else.** The three containers share an internal Docker network and need no internet access at run time.

**On Apple-silicon Macs**, SQL Server's x86 image runs under emulation (Rosetta), which is slower but works.

## Expected result

- `./run.sh`: **REPRODUCED**. Editor B: HTTP 500 after about 5 s, with "Failed to acquire write lock for id: -333." in the log; a sleeping session holding X on -333; after `KILL`, HTTP 200.
- `./run.sh control`: **CONTROL OK**. Every save returns HTTP 200, and nothing holds the lock.

See [CLAUDE-REPORT.md](../CLAUDE-REPORT.md), section 3.2, for the mechanism and the proposed fixes.

---

*Written with Claude (Anthropic).*
