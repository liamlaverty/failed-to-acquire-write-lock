# Proposed fix 1: load the branch in bulk when reloading the URL alias cache

*Part of the investigation of [umbraco/Umbraco-CMS#14195](https://github.com/umbraco/Umbraco-CMS/issues/14195). See [CLAUDE-REPORT.md](CLAUDE-REPORT.md), section 3.4 (route 4).*

## Issue under consideration

After any change that refreshes a whole branch, Umbraco reloads its in-memory URL alias cache for that branch. That includes publishing with descendants, unpublishing, moving, copying, trashing or restoring a page with children, and **sorting a folder's children by a field**.

The reload (`DocumentUrlAliasService.UpdateAliasCacheWithDescendantsAsync`) opens **one** scope and loads every page of the branch **one at a time** with `ContentService.GetById`. Each load takes the content read lock (S on `umbracoLock` -333) in a child scope, which joins the outer transaction. So the read lock is held from the first page until the last one has loaded.

While it is held, every save, publish, move or delete waits. When the reload takes longer than 5 seconds, they fail with `Failed to acquire write lock for id: -333`.

The reload runs on **every server** of a load-balanced site, when it processes the cache instruction. So a server that nobody is using can block an editor's save on another server.

## Rationale

- **The reload only fills an in-memory cache, and writes nothing to the database.** It needs no consistent snapshot of the whole branch, so there is no reason to hold one lock across it.
- **The repository cache for the branch has just been cleared**, so every page goes to the database: three queries per page. The time is set by database round trips, about 3 ms per page here. Extracting the aliases takes under 0.2 % of it.
- **The URL-segment reload right next to it already does this.** `DocumentUrlService.UpdateUrlSegmentCacheWithDescendantsAsync` loads the same branch with one paged query, in a few statements.

## Proposed change

In `DocumentUrlAliasService.UpdateAliasCacheWithDescendantsAsync`:
- `src/Umbraco.Core/Services/DocumentUrlAliasService.cs:422`–`:437` on `v17/dev`;
- `:388` on 17.8.3.

Replace the per-page `GetById` loop with a bulk load of the branch: `GetById(root)`, then `GetPagedDescendants(root.Id, …)`, as `UpdateUrlSegmentCacheWithDescendantsAsync` does (`DocumentUrlService.cs:663`–`:675`). Extract the aliases from the loaded documents.

To bound the hold whatever the size of the branch, load it in pages, for example 500 documents, **each page in its own scope**.

## Demonstrated in scenario

[Scenario 3: sort children](scenario-3-sort-children/). With `INSTANCES=2`, it also shows a second server's reload blocking saves after the sort has returned.

## Measured effect

- **Integration test**, a branch of 2,000 pages with 32 properties each, the reload alone:
  - read-lock hold **5.8–6.0 s → 0.70 s**;
  - statements **6,003 → 9**;
  - the alias cache was **identical** on every page.
- **The same, at 8 properties:** 4.4–4.5 s → 0.37 s.
- **An alternative**, keeping one `GetById` per page but giving each page its own scope: the longest single hold was 12 ms or less. Total work rose by about 30 %, and it opened one transaction per page. The bulk load is preferred.
- **Before the fix:** at 2,000 pages × 32 properties, a concurrent save failed with -333 in **10 of 10** runs. The hold grows at about 2.2 ms per page with 8 properties, and 2.9 ms with 32. It crosses 5 s at about 1,700–2,200 pages on the test server.

## Bug fix or design change?

**Bug fix.** The behaviour (an alias cache filled from the branch) is unchanged. Only how the pages are loaded, and how long the lock is held, change.

## Trade-offs and risks

- **Memory.** A bulk load of a very large branch materialises many documents at once. Paging bounds that.
- **Consistency.** Paging in separate transactions lets a concurrent save change a page between two pages of the reload. Because the reload is cache-only, and a save refreshes its own page's aliases, the next refresh corrects any stale entry. That still deserves a test.

## Workaround available today

There is no configuration switch. Sites with large flat folders can:
- avoid "Sort by field" and publish-with-descendants on very large branches during busy periods;
- spread large folders into smaller ones (the hold grows with the pages in the branch).

## Compatibility

No public API changes. The method keeps its signature and its result. This is safe within a major version.

## Related upstream work

- `b87d519bf28` ([#22890](https://github.com/umbraco/Umbraco-CMS/pull/22890)), "Cache: Only write to url table on a single server in load balanced environments to remove lock contention", introduced this cache-only reload path. It removed the writes, but kept the per-page load inside one scope.
- [#24987](https://github.com/umbraco/Umbraco-CMS/pull/24987) (open) moves the URL **segment** writes into the content transaction. It does not change this alias reload, which remains the larger post-commit read-lock holder after a branch publish.

## Confidence and open questions

- The fix was measured in a scratch copy, in integration tests on SQL Server 2022 under CPU emulation. It was not measured on native hardware.
- The per-page cost is round-trip bound, so the threshold moves with the database's latency. The shape of the problem doesn't.
- With several servers, their reloads overlap. With three servers 0.5 s apart, the combined hold was 1.66 times one server's. The fix shortens each of them.

## How to verify

- **Browser:** `./run.sh` in `scenario-3-sort-children` against a build with the fix. No save should fail, and the DMVs should show no read-lock hold above about 1 s. The same goes for `INSTANCES=2 ./run.sh`.
- **Integration test:** invoke `ContentCacheRefresher` with a `RefreshBranch` payload for a 2,000-page branch, as another server would. Assert that a concurrent save started 200 ms later succeeds, and that the alias cache matches a full rebuild.

---

*Written with Claude (Anthropic).*
