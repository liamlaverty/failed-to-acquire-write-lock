# Scenario 4: saving a document type locks out editors working on other types

This scenario reproduces `Failed to acquire write lock for id: -333` ([#14195](https://github.com/umbraco/Umbraco-CMS/issues/14195)) on a default Umbraco 17.8.3 site, with **no custom code running**. One editor changes a document type that many pages use. While Umbraco rewrites and re-caches every page of that type, it holds the content write lock. Another editor's save fails, **even though it is a page of a different type**.

## What happens

1. At start-up, the site creates its demo content:
   - "WriteLockLookKit Demo Site": 12,000 published pages of one document type, "WriteLockLookKit Page", with 8 properties, in sections of 100;
   - "WriteLockLookKit Other Site": 200 pages of a **different** type;
   - editor and reader accounts.

   That's the only purpose of `site/WriteLockLookKitDemo.cs`, and it adds no runtime behaviour.
2. Editor A opens the document type **WriteLockLookKit Page → Settings**, turns on **Allow vary by culture**, and saves.
3. Umbraco takes the content write lock (X on the `umbracoLock` row -333) and the content-type lock at the save's first database access. Then, in **one transaction**:
   - it moves every page's name data to its new, culture-variant shape;
   - it rebuilds the published-cache rows (`cmsContentNu`) of every page of the type.

   This is the default `ContentTypeRebuildMode`, `Immediate`.
4. Editor B saves a page of the **other** type, at the same moment. The save waits 5 seconds for the lock, then fails with **`Failed to acquire write lock for id: -333.`**
5. Once the document type's transaction has committed, B's saves succeed again.

The hold grows with the number of pages of the type. A change that composes into other types (a composition) multiplies it by every page of every type that uses the composition. Which edits rebuild:

| Edit | Rebuilds every page? |
|---|---|
| Rename the type's alias or a property's alias; change the type's or a property's variation; remove a composition | **Yes** |
| Add a property; remove a property | No (about 50 ms whatever the size) |

## Run it

You need Docker with Compose. The first run builds two images and pulls Microsoft's SQL Server and Playwright images, which takes several minutes. Seeding 12,000 pages takes about 10 more.

```bash
./run.sh                   # the issue: A turns on "vary by culture" and saves while B saves another type
./run.sh control           # the control: B saves with no document type save running
DEFERRED=1 ./run.sh        # the shipped mitigation: Umbraco:CMS:Cache:ContentTypeRebuildMode = Deferred
WRITE_TIMEOUT=20 ./run.sh  # the write-lock timeout, in seconds (Umbraco's default is 5)
SEED_PAGES=20000 ./run.sh  # more pages (use this on fast hardware)
```

Each run starts from a clean database and writes `results/<timestamp>-<mode>/report.md`, with:
- the verdict;
- what each of B's saves returned, and how long A's save took;
- which session held the lock, in which mode, about once a second (SQL Server DMVs);
- reader latency, from a third back-office session (reader C) and anonymous public requests, as in scenario 3;
- the errors from the site's log;
- screenshots.

Set `KEEP=1` to leave the containers running. The accounts (`demo-look-kit-write-lock-editor-a@…`, `…-editor-b@…`, `…-reader-c@…`) and the password (`DEMO_ONLY_Password_1!`) are fixed in `run.sh` and are **for this local demonstration only. Never reuse them, or this pattern, anywhere else.** The containers share an internal Docker network and need no internet access at run time.

**Page count and hardware.** The failure needs the save's transaction to hold the lock for more than 5 seconds, and B's save to arrive early in it.
- **On an Apple-silicon Mac**, where SQL Server's x86 image runs under Rosetta emulation, turning on "vary by culture" costs about 0.6 ms per page. 12,000 pages held the lock for 7.8 s; 6,000 pages held it for 3.5 s, and no save failed.
- **On native, faster hardware**, use more pages (`SEED_PAGES`), or a heavier edit: changing a property's variation as well roughly doubles the cost per page.

## Measured

| Run (12,000 pages) | Write lock held by A's save | B's saves of another type | Back-office reads (max) | Public reads (max) |
|---|---|---|---|---|
| `./run.sh` | **7.8 s** | **1 of 20 failed with -333** (after 5.9 s); the next two waited 1.6 s and 4.9 s | 7.9 s | 0.2 s |
| `DEFERRED=1 ./run.sh` | 0.4 s | 0 of 20 failed; the slowest took 0.8 s | 0.5 s | 0.2 s |
| `./run.sh control` | none | succeeded | — | — |

- **`Deferred` removes the cache rebuild from the transaction.** What remains under the lock is the data move. It costs about 0.4 ms per page for a variation change, and nothing for a rename.
- **Editor A waits much longer than the lock.** A's save request took about 4 minutes (3.5 with `Deferred`). Nearly all of that came after the commit, in short transactions that don't block other saves.
- **The public site doesn't stall.** Public reads take no content lock, and stayed under 0.2 s.

## Data type saves

The thread also reports the error on **data type** saves. On Umbraco 17, a data type save takes **no** distributed lock at all, whatever is changed:
- configuration;
- the property editor;
- the value storage type;
- a block list's allowed blocks.

Its transaction writes three rows, and the cache refreshers after it only clear in-memory caches. We measured this at 1,000 and 4,000 pages, and no concurrent save waited.

On Umbraco 13, the data type cache refresher did take the content read lock while the NuCache published cache rebuilt its content types. That is the likely source of the older reports.

## The fix, in short

- **Configuration, already shipped:** set `Umbraco:CMS:Cache:ContentTypeRebuildMode` to `Deferred`, or make it the default.
- **In code:** batch the data move (`ContentTypeRepositoryBase`) by page ranges. It can't simply leave the transaction without a design for keeping the schema and the data consistent.

See [CLAUDE-REPORT.md](../CLAUDE-REPORT.md) for the full investigation.

---

*Written with Claude (Anthropic).*
