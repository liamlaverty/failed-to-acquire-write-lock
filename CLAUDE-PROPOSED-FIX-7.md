# Proposed fix 7: publish large branches in bounded batches

*Part of the investigation of [umbraco/Umbraco-CMS#14195](https://github.com/umbraco/Umbraco-CMS/issues/14195). See [CLAUDE-REPORT.md](CLAUDE-REPORT.md), section 3.1 (route 1) and section 6.1.*

## Issue under consideration

"Publish with descendants" (`ContentService.PublishBranch`) takes the content write lock (X on `umbracoLock` -333, `ContentService.cs:2489`), and publishes **every page of the branch in one transaction**.

The work inside the lock grows in a straight line with the pages and their properties: 17 + P/2 SQL commands and 11 + 2P rows per page. On the test server, it held the lock for about N × (12.8 ms + 0.6 ms × P), so it passes 5 seconds at roughly 300 pages with 8 properties, or 175 pages with 32.

Every other editor's save, anywhere in the site, waits for it. Past 5 seconds, they fail with `Failed to acquire write lock for id: -333`. New back-office reads queue behind those waiting saves, so the content tree stalls too.

## Rationale

- **Holding one lock across a whole branch makes the failure a matter of site size.** The larger the branch, the more editors fail. Our measurements show the failure rate growing with the branch, and none below the threshold.
- **Batches bound the hold.** Each batch holds the lock for a fixed amount of work, so other editors' saves get in between batches.

## Proposed change

In `ContentService.PublishBranch`, publish the descendants in batches (for example 50–100 pages), **each in its own scope and transaction**. Raise the branch-level notifications once, at the end:
- `ContentTreeChangeNotification` with `RefreshBranch`;
- `ContentPublishedNotification` for all published pages.

## Demonstrated in scenario

[Scenario 1: publish with descendants](scenario-1-publish-with-descendants/).

## Measured effect

- **Integration test**, 556 pages, scratch version with small batches:
  - the longest write-lock hold fell from **9.6–45 s to 0.23–0.36 s**;
  - a concurrent save took 15–178 ms, with 0 of 3 failing;
  - the total publish time didn't change.
- **Integration test**, 400 pages: one section of 50 pages or fewer per transaction held the lock for at most 1.1–1.4 s. 0 of 71 concurrent saves failed.
- **Before the fix, in the browser**, 600 pages: an editor's save failed after 6.8 s.

## Bug fix or design change?

**Design change.** It gives up the single-transaction guarantee of a branch publish.

## Trade-offs and risks

- **Atomicity.** If a page fails part-way through, the earlier batches stay published. Today the whole branch rolls back. Options include reporting partial results, which the method already returns per page, or an opt-in setting.
- **Notifications.** Handlers that expect the branch's pages in one `ContentPublishedNotification`, and in one transaction, may need to adapt.
- **Readers between batches** can see a partly published branch. Today they see it all at once, at the commit.

## Workaround available today

- Publish large branches in smaller parts (one section at a time), or at quiet times.
- Raising the write-lock timeout turns the failures into waits. But other editors' saves then hang for as long as the publish, and back-office reads stall even longer (9–11 s in our runs with 600 pages). It's a trade, not a fix.

## Compatibility

Behaviour changes (atomicity and the notification shape), so it belongs in a **major version**, or behind an opt-in setting within one.

## Related upstream work

None known that batches branch publishing.

## Confidence and open questions

- The linear law was measured up to 400 pages per branch, under emulation. Faster hardware moves the threshold to larger branches, but not the shape.
- The best batch size depends on the server. A setting, rather than a constant, may be wiser.

## How to verify

- **Browser:** `./run.sh` in `scenario-1-publish-with-descendants` against a build with the fix. Editor B's save should succeed during the publish, and the DMVs should show no write-lock hold above about 1 s.
- **Integration test:** publish a 600-page branch with a concurrent save every 500 ms. Assert no -333 failure, that every page is published, and that the branch notification is raised once.

---

*Written with Claude (Anthropic).*
