# Proposed fix 6: smaller locked pages when Examine rebuilds an index

*Part of the investigation of [umbraco/Umbraco-CMS#14195](https://github.com/umbraco/Umbraco-CMS/issues/14195). See [CLAUDE-REPORT.md](CLAUDE-REPORT.md), section 3.7 (start-up work).*

## Issue under consideration

When a server's Examine indexes are empty, Umbraco rebuilds them in the background, about a minute after start. All of them are rebuilt after a **cold boot**, which happens:
- on a new server's first start;
- when its last-synced cache instruction has been pruned;
- when more than `MaxProcessingInstructionCount` (1,000) instructions are pending.

The content populator (`ContentIndexPopulator.cs:282` and `:313`) reads the content in pages of `Umbraco:CMS:Indexing:BatchSize` documents, **10,000 by default**. Each page is loaded with all its properties, under the content read lock (S on `umbracoLock` -333, `ContentService.cs:979`).

Editors are already working while this runs. When a page takes more than 5 seconds to load, every save that arrives in that window fails with `Failed to acquire write lock for id: -333`.

## Rationale

- **The lock is held per page, so the page size sets the hold.** A smaller page bounds it, whatever the size of the site.
- **An index rebuild doesn't need a consistent snapshot of the content tree.** A save that happens during the rebuild is indexed by its own handler. So the populator could also read without the content lock.

## Proposed change

Two options, which can be combined:
1. **Lower the default** of `IndexingSettings.BatchSize` (`src/Umbraco.Core/Configuration/Models/IndexingSettings.cs:12`), for example to 2,500.
2. **Read index pages without the ContentTree lock**, through a populator-specific read path that doesn't call `ReadLock(Constants.Locks.ContentTree)`.

## Demonstrated in scenario

[Scenario 5: start-up](scenario-5-start-up/), `./run.sh join` and `./run.sh cold`, with `INDEX_BATCH_SIZE=2500` for comparison.

## Measured effect

- **Integration test**, 21,045 documents:

  | Batch size | Longest read-lock hold per page | Saves failing during the rebuild |
  |---|---|---|
  | 10,000 (default) | 2.6–3.6 s on a quiet server; 5.4–18.4 s on a busy one | 5 of 10 runs failed at least one save |
  | 2,500 | 0.92–1.04 s | 0 of 54 saves |
  | 1,000 | 0.59–1.23 s | 1 of 116 (first run, cold buffers) |

  The whole rebuild took 16 s at 2,500, against 13–37 s at 10,000.
- **Browser**, 20,000 pages, quiet server: the default held the lock for 2.4–2.8 s per page and no save failed. At 2,500 it held it for 1.0 s.

## Bug fix or design change?

- Option 1 is a **default change**: configuration that already exists.
- Option 2 is a **design change**: a lock-free read path for indexing.

## Trade-offs and risks

- **Smaller pages mean more queries**, but total rebuild time didn't grow in our measurements.
- **A lock-free read** could index a document in the middle of a change. The save's own index handler then corrects it, but ordering edge cases (a delete during the rebuild, for example) need a test.

## Workaround available today

- Set `Umbraco:CMS:Indexing:BatchSize` lower, for example to 2,500.
- On releases that include `52f9b3035bd` (after 17.8.3; it is not in 17.8.3), the opt-in `Umbraco:CMS:Indexing:LoadOnlyPropertiesForIncludedFields` also reduces the work per page.
- Keep `umbraco/Data/TEMP` between deployments where possible, so that restarts don't find empty indexes.

## Compatibility

- Option 1 changes a default only.
- Option 2 changes internal behaviour only.

Both are safe within a major version.

## Related upstream work

`52f9b3035bd` ([#24264](https://github.com/umbraco/Umbraco-CMS/pull/24264)) added the opt-in `Indexing:LoadOnlyPropertiesForIncludedFields`. It is on `v17/dev`, not in 17.8.3.

## Confidence and open questions

- The failures need a slow or busy database. On a quiet server, the default page stayed under 5 s at 20,000 pages, in the browser and in half of the integration runs.
- Integration timings were disturbed by other work on the same host. The slow runs were 2–7 times slower than the fast ones, with identical work. The blocking evidence doesn't depend on those timings.

## How to verify

- **Browser:** `./run.sh join` in `scenario-5-start-up` with the new default. The DMVs should show read-lock holds of about 1 s, and no failed saves.
- **Integration test:** rebuild all indexes over 20,000 documents with a concurrent save every 500 ms. Assert no -333 failure, and an index document count equal to the content count.

---

*Written with Claude (Anthropic).*
