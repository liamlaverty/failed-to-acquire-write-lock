# Proposed fix 2: take the tree write lock before the first read, in every "load, then change" operation

*Part of the investigation of [umbraco/Umbraco-CMS#14195](https://github.com/umbraco/Umbraco-CMS/issues/14195). See [CLAUDE-REPORT.md](CLAUDE-REPORT.md), section 3.3 (route 3).*

## Issue under consideration

Several routine operations load an item and then change it, inside **one** transaction:
- **trash**, **delete**, **move**, **restore** and **copy**, through the editing services;
- **unpublish**;
- **publish with descendants**.

The load (`ContentService.GetById`) takes the tree's **read** lock (S on `umbracoLock` -333 for documents, -334 for media). The change then asks for the **write** lock (X) on the same row. On SQL Server, that is a lock conversion.

When two of these run at the same time on different items, each holds S, and each waits for the other to let go before it can convert to X. That's a deadlock. SQL Server kills one of them with error 1205. If anything stalls between one operation's read and its write, the other can't convert either, and it fails with `Failed to acquire write lock for id: -333`. A slow handler for a cancellable notification is one example of such a stall.

Meanwhile, other editors' saves, and new readers, queue behind the pending conversion for up to about 5 seconds.

## Rationale

- **The fix is already the rule elsewhere in Umbraco.** `30a57dd5f55` fixed exactly this shape for `PublishAsync`, by taking the write lock first. The paths below were not changed.
- **Taking the write lock first removes the conversion.** The second operation waits for the first to finish, and then runs. The extra time under the write lock is only the load, a few milliseconds.

## Proposed change

Queue the tree write lock on the **outer** scope, before the first read, in:
- `ContentEditingServiceBase` (`src/Umbraco.Core/Services/ContentEditingServiceBase.cs` on `v17/dev`):
  - `HandleDeletionAsync` (`:368`–`:409`);
  - `HandleMoveAsync` (`:430`–`:469`);
  - `HandleCopyAsync` (`:487`–`:503`).

  The lock depends on the content kind: -333 for documents, -334 for media, -335 for members. It could come from an abstract `TreeLockId` on each editing service. On 17.8.3 the same methods are at `:337`–`:378`, `:399`–`:438` and `:456`–`:472`.
- `ContentPublishingService.UnpublishAsync` (`:419`–`:420`) and `PerformPublishBranchAsync` (`:345`–`:346`).
- For completeness: `ContentBlueprintEditingService` delete and move, and `ContentTypeServiceBase.DeleteAsync` (`WriteLockIds` before `GetAsync`).

## Demonstrated in scenario

Not yet in a browser scenario. It is reproduced in integration tests on SQL Server.

## Measured effect

| Pair, run at the same moment on different items | Before | With the write lock first |
|---|---|---|
| Trash + trash (documents) | 10/10 deadlocks | **0/10** |
| Move + move | 10/10 | **0/10** |
| Trash + trash (media) | 10/10 | **0/10** |
| Unpublish + unpublish, or + publish with descendants | 20/20 (barrier); 39/200 with natural timing | **0/10** |

With the fix:
- concurrent readers took a median of 16–18 ms (before: up to 4.3 s);
- a bystander save took 19–37 ms (before: up to 3.6 s).

## Bug fix or design change?

**Bug fix.** It applies an existing rule (`30a57dd5f55`) to the paths that missed it.

## Trade-offs and risks

- **The write lock is held for slightly longer:** the duration of the load, typically a few milliseconds.
- **These operations now serialise with each other at the start rather than the end.** They already had to serialise at the write, so throughput doesn't change.
- **When an item is in the repository cache, no read lock is taken today**, so those cases don't deadlock now. The fix changes nothing for them except taking X slightly earlier.

## Workaround available today

There is no configuration switch.
- Deadlocks happen only when the item is **not** in the repository cache. Opening an item in the back office before trashing or moving it avoids the read lock.
- Bulk actions from a list view, items nobody has opened for 5 minutes, and changes made on another server leave the cache cold.

## Compatibility

No public API change. The lock is taken earlier inside the same operation. This is safe within a major version.

## Related upstream work

- `30a57dd5f55` ([#21105](https://github.com/umbraco/Umbraco-CMS/pull/21105)), "Content Publishing: Fix deadlocks by acquiring WriteLock at outer scope": the same fix for `PublishAsync`. It is in 17.8.3.
- `326cc3ce500` ([#24317](https://github.com/umbraco/Umbraco-CMS/pull/24317)), "Members: Avoid deadlock on concurrent member updates on SQL Server": the same shape for member updates. It is on `v17/dev`, not in 17.8.3.
- `7d813667c3a` queues the write lock before the cancellable notifications inside save, delete, copy and versions. It covers notifications inside the service methods, but not the outer read in the editing services.

## Confidence and open questions

- Measured in integration tests on SQL Server 2022, with scratch copies of the fixed paths for trash, move and media trash. Unpublish and publish-with-descendants were measured in an earlier round.
- How often production entries are cold when editors trash or move is unknown.
- Paths with the same shape that depend on installed handlers were not exercised. One example: a reading handler for `ContentRollingBackNotification`.

## How to verify

- **Integration test:** two concurrent trashes (or moves) of different documents with a cold repository cache, meeting at a barrier between the load and the change. Assert there is no SQL error 1205 and no -333 timeout, and that a concurrent read completes in milliseconds.
- **Browser:** a future scenario with two editors trashing items from a list view at the same moment.

---

*Written with Claude (Anthropic).*
