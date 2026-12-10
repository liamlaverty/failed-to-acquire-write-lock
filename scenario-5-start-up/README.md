# Scenario 5: a server's start-up locks out editors on another server

This scenario reproduces `Failed to acquire write lock for id: -333` ([#14195](https://github.com/umbraco/Umbraco-CMS/issues/14195)) on a default Umbraco 17.8.3 site with two servers sharing one database. One server is redeployed with a change to its URL segment providers, as adding a package can do. While it starts, it rebuilds every document's URL segments under the content **read** lock. An editor's save on the **other** server fails.

## What happens

1. At start-up, site 1 creates its demo content: 20,000 published pages in sections of 100, a small "WriteLockLookKit Other Site", and a second editor account. Then it restarts once, so every mode starts from a server that has already been restarted. Site 2 joins the same database, with Umbraco's default load-balancing set-up.
2. Editor B signs in on **site 2** and saves a page about every half second, for 4 minutes.
3. Site 1 is redeployed with one extra URL segment provider. The provider is inert: it is appended after Umbraco's default provider, so it never supplies a segment, and it never reports a change. It stands in for a package that adds a provider.
4. At start-up, site 1 compares its list of URL segment providers with the list stored in the database (`UmbracoUrlGeneration`). They differ, so it rebuilds every document's URL segments. It loads all documents under the content read lock (S on the `umbracoLock` row -333) and holds that lock until its URL initialisation finishes.
5. Editor B's save that arrives in that window waits 5 seconds for the write lock, then fails with **`Failed to acquire write lock for id: -333.`** The other saves succeed.

The rebuild runs only on a server that isn't a Subscriber (a single server, or the scheduling publisher), and only when the stored provider list differs. Upgrading past Umbraco 15.0 or 17.3 also resets the stored list (the `RebuildDocumentUrls` and `OptimizeInvariantUrlRecords` migrations). That means the first start after those upgrades should rebuild too. This follows from the code and isn't demonstrated here.

## Other start-up work (measured, no failure on this machine)

When a server's Examine indexes are empty, it rebuilds them in the background about a minute after start. That happens for a new server joining (its first start is a "cold boot") or a container that has lost its `umbraco/Data/TEMP` folder. The rebuild reads pages of `Umbraco:CMS:Indexing:BatchSize` documents (10,000 by default), each page under the content read lock. Here, at 20,000 pages, each locked page took at most 2.4–2.8 s, so no save failed. On a slower or busier database the same page can take longer than 5 s; our container measurements saw that in 5 of 10 runs. A smaller batch size bounds it.

## Run it

You need Docker with Compose. The first run builds two images and pulls Microsoft's SQL Server and Playwright images, which takes several minutes. Seeding 20,000 pages takes about 10 more.

```bash
./run.sh deploy                     # the issue: site 1 is redeployed with one more URL segment provider while B saves on site 2
./run.sh deploy-control             # the control: the same redeployment, with no change to the providers
./run.sh join                       # a second server starts for the first time and rebuilds its indexes, while B saves on site 1
./run.sh cold                       # site 1 restarts with empty indexes, and B saves on it while they rebuild
INDEX_BATCH_SIZE=2500 ./run.sh join # the index rebuild with smaller locked pages (Umbraco's default is 10000)
```

Each run starts from a clean database and writes `results/<timestamp>-<mode>/report.md`, with:
- the verdict;
- the server events (restart, redeploy, start) and every one of B's saves, timestamped;
- which server and session held the lock, in which mode, about once a second (SQL Server DMVs);
- the holding server's start-up log lines ("Rebuilding all document URLs.", index rebuilds);
- the errors from the log of B's server;
- a screenshot of B's first failed save.

`SEED_PAGES` sets the size of the site, and `DURATION_S` how long B keeps saving (default 240). Set `KEEP=1` to leave the containers running. The accounts (`demo-look-kit-write-lock-editor-a@…`, `…-editor-b@…`) and the password (`DEMO_ONLY_Password_1!`) are fixed in `run.sh` and are **for this local demonstration only. Never reuse them, or this pattern, anywhere else.** The containers share an internal Docker network and need no internet access at run time. Each site keeps `umbraco/Data` in a named volume, so a redeployed container keeps its indexes and only the provider list changes.

## Measured (20,000 pages, on an Apple-silicon Mac with SQL Server under emulation)

| Mode | What the starting server held | Editor B's saves |
|---|---|---|
| `deploy` (two runs) | **S on -333 for 6.7 s and 6.2 s**, on site 1, rebuilding URLs | **1 of 281 and 1 of 282 failed with -333**, on site 2; the DMVs name site 1 as the blocker |
| `deploy-control` | no URL rebuild | 0 of 285 failed (slowest 2.6 s) |
| `join` | S for up to 2.4 s per index page, on site 2 | 0 of 285 failed (slowest 2.3 s) |
| `join`, `INDEX_BATCH_SIZE=2500` | S for up to 1.0 s | 0 of 290 failed |
| `cold` | S for up to 2.8 s per index page | 0 of 280 failed (slowest 3.1 s) |

Only the save that arrives early in the hold fails. The rebuild is one window of a few seconds per start-up, which matches reports of failures "after each deployment" that then go away.

**Size and hardware.** The URL rebuild loads every document, so its hold grows with the size of the site (about 0.5 ms per document here, plus a fixed part). On faster hardware, use a bigger site (`SEED_PAGES`).

## The fix, in short

- Rebuild the URLs in pages, each in its own short transaction, outside `InitAsync`'s outer scope (`DocumentUrlService`), so the read lock is never held across the whole site.
- For the index rebuild: set `Umbraco:CMS:Indexing:BatchSize` lower (2,500 held the lock for about 1 s here). Alternatively, read index pages without the content lock: a concurrent save is indexed by its own handler anyway.

See [CLAUDE-REPORT.md](../CLAUDE-REPORT.md) for the full investigation.

---

*Written with Claude (Anthropic).*
