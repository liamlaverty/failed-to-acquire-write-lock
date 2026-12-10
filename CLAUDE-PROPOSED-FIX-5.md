# Proposed fix 5: rebuild document URLs at start-up in pages, not under one read lock

*Part of the investigation of [umbraco/Umbraco-CMS#14195](https://github.com/umbraco/Umbraco-CMS/issues/14195). See [CLAUDE-REPORT.md](CLAUDE-REPORT.md), section 3.7 (start-up work).*

## Issue under consideration

At start-up, `DocumentUrlService.InitAsync` compares the stored list of URL segment providers (the `UmbracoUrlGeneration` key value) with the providers the site now has. When they differ, it rebuilds the URL segments of **every document** (`RebuildAllUrlsAsync`).

The rebuild runs in a child scope of `InitAsync`'s outer scope. So the content read lock (S on `umbracoLock` -333), taken when it loads every document, is held until the whole URL initialisation finishes (`DocumentUrlService.cs:300`–`:340`, lock at `:365`).

The lists differ in three cases:
- after a **deployment that adds or removes a URL segment provider**, which a package can do;
- on the first start after upgrading past Umbraco 15.0 or 17.3, whose migrations reset the stored value (`RebuildDocumentUrls`, `OptimizeInvariantUrlRecords`);
- on any other change to the providers.

The starting server doesn't serve requests until it's done. But on a load-balanced site, editors on the **other** servers are working, and their saves fail with `Failed to acquire write lock for id: -333` while the rebuild holds the read lock. Subscribers skip the rebuild; the server that runs it is a single server or the scheduling publisher.

## Rationale

- **The rebuild has no need to hold one lock across the whole site.** Each document's URL segments can be computed and written independently.
- **It runs exactly when operators are least likely to look for it:** during a deployment, on another server. The failures then stop by themselves, which matches the thread's reports of errors "after each deployment".

## Proposed change

In `DocumentUrlService`, `src/Umbraco.Core/Services/DocumentUrlService.cs`:
- Move `RebuildAllUrlsAsync` (`:364`–`:373`) out of `InitAsync`'s outer scope (`:300`).
- Rebuild in pages (for example 500 or 1,000 documents), **each page in its own scope and transaction**, taking the read lock per page.
- Store the provider-list key only after the last page succeeds, so that an interrupted rebuild runs again on the next start.

## Demonstrated in scenario

[Scenario 5: start-up](scenario-5-start-up/), `./run.sh deploy`, with `./run.sh deploy-control` as the control.

## Measured effect

The fix itself has **not been measured**. The problem was:
- **Browser**, 20,000 pages, two servers: redeploying site 1 with one extra (inert) URL segment provider made it hold the read lock for **6.7 s and 6.2 s** in two runs. An editor's save on site 2 failed with -333 in both. The same redeployment with no provider change caused no rebuild, and nothing failed.
- **Integration test**, 21,045 documents: the rebuild held the read lock for 7.1–25.6 s (median 13.8 s), and failed a concurrent save in **10 of 10** runs. It was 4.8 s even at 1,112 documents.

## Bug fix or design change?

**Bug fix**, in how long a lock is held. The design of the rebuild (when it runs, and what it produces) stays the same.

## Trade-offs and risks

- **Consistency.** With separate transactions, a document saved during the rebuild could be rebuilt from data that changes a moment later. A save writes its own URL segments, so the last writer should win. That needs a test, including for branch publishes and moves during the rebuild.
- **Start-up time** doesn't shrink. The rebuild still runs before the server serves requests. Paging only stops it blocking the other servers' editors.
- **Partial rebuilds** after a crash are handled by storing the key only at the end.

## Workaround available today

- Deploy changes to URL segment providers (adding or removing packages that register one), and upgrades across 15.0 or 17.3, at a quiet time.
- On a load-balanced site, expect saves on the other servers to fail for the length of the rebuild, once per such deployment.

## Compatibility

No public API change. The rebuild runs at the same moment, and produces the same URL rows. This is safe within a major version.

## Related upstream work

- `734b3cce2ca` (2024) introduced the start-up URL rebuild.
- [#24987](https://github.com/umbraco/Umbraco-CMS/pull/24987) (open) persists URL segments inside the content transaction, and adds a start-up repair that holds `ReadLock(ContentTree)` for its whole run. The two should be coordinated, so the repair doesn't reintroduce a long start-up read lock.

## Confidence and open questions

- The problem is measured. The fix is not.
- That the upgrade migrations reset the key comes from the code. It hasn't been demonstrated.
- A related start-up rebuild of the published cache (`cmsContentNu`, when the serializer changes) holds the read lock in one transaction over every document: 24–54 s at 21,045 documents. On `v17/dev` its lock is deliberate: `adbebfde1a3`, which isn't in 17.8.3, added it to prevent a deadlock with publishes. On 17.8.3 it takes no lock, and can deadlock publishes instead. Paging it needs more care. It isn't part of this proposal.

## How to verify

- **Browser:** `./run.sh deploy` in `scenario-5-start-up` against a build with the fix. The redeployed server logs `Rebuilding all document URLs.`, and no read-lock hold above about 1 s appears in the DMVs. No save on the other server fails.
- **Integration test:** change the stored provider key, run the URL initialisation with 10,000+ documents, and save on another thread. Assert that the save succeeds, and that the URL table matches a single-transaction rebuild.

---

*Written with Claude (Anthropic).*
