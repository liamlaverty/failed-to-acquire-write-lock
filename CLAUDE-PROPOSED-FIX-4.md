# Proposed fix 4: make `ContentTypeRebuildMode = Deferred` the default

*Part of the investigation of [umbraco/Umbraco-CMS#14195](https://github.com/umbraco/Umbraco-CMS/issues/14195). See [CLAUDE-REPORT.md](CLAUDE-REPORT.md), section 3.7 (document type saves).*

## Issue under consideration

Saving a document type takes the content write lock and the content-type lock (`ContentTypeServiceBase{TRepository,TItem}.cs:993`, with `ContentTypeLocks.cs:29`). Some edits then rebuild the published-cache rows (`cmsContentNu`) of **every page of that type**, inside the same transaction:
- renaming the type's or a property's alias;
- changing a variation;
- removing a composition.

With a composition, the rebuild covers every page of every type that uses it.

With the default `ContentTypeRebuildMode = Immediate`, the rebuild runs in the save's transaction (`CacheRefreshingNotificationHandler` → `DocumentCacheService.Rebuild`). Every other editor's save, of any page of any type, waits for it. Past 5 seconds, they fail with `Failed to acquire write lock for id: -333`.

## Rationale

- **The rebuild is cache work.** It doesn't need to be atomic with the schema change. A background rebuild just after the commit gives the same result.
- **Umbraco already ships the alternative.** `ContentTypeRebuildMode = Deferred` (since 17.4.0) moves the rebuild after the commit, into short background transactions that take no content lock. Making it the default protects every site, not only those that know about the setting.

## Proposed change

Change the default of `CacheSettings.ContentTypeRebuildMode` from `Immediate` to `Deferred` (`src/Umbraco.Core/Models/CacheSettings.cs:40`). Sites that need the old behaviour can set `Umbraco:CMS:Cache:ContentTypeRebuildMode = Immediate`.

## Demonstrated in scenario

[Scenario 4: document type save](scenario-4-document-type-save/). `DEFERRED=1 ./run.sh` shows the effect.

## Measured effect

- **Browser**, turning on "vary by culture" for a type with 12,000 pages:

  | | Immediate (today's default) | Deferred |
  |---|---|---|
  | Write lock held by the save | 7.8 s | 0.4 s |
  | Another editor's saves | 1 of 20 failed with -333 | 0 of 20 failed |
  | Back-office reads (max) | 7.9 s | 0.5 s |

- **Integration test:** renaming a property on a composition used by 4 types × 1,000 pages held the lock for 2.4–4.5 s with Immediate. With Deferred it held it for 2–47 ms. The background rebuild finished 0.3–2.3 s after the save, and took no content lock.

## Bug fix or design change?

**A default change** (design). The mechanism already exists and is supported.

## Trade-offs and risks

- **There's a short window after the save.** In our tests, the type's published-cache rows were deleted and then re-inserted about 1 s later by the background rebuild. How front-end requests behave in that window was **not tested**, and should be before the default changes.
- **What stays inside the lock** is the data move for a variation change: about 0.4 ms per page, more with version history. At very large sizes that can still cross 5 s, around 12,000 pages here.
- **Multi-server timing.** Other servers see the rebuilt rows when the background work finishes, not at the commit.

## Workaround available today

Set `Umbraco:CMS:Cache:ContentTypeRebuildMode` to `Deferred` (17.4.0 and later).

## Compatibility

No API change, but a **behaviour** change: the published cache for the type is up to date shortly after the save, not at it. It's best introduced in a major version, or in a minor version with a clear release note.

## Related upstream work

- `518adf51b03` ([#22194](https://github.com/umbraco/Umbraco-CMS/pull/22194)) introduced `ContentTypeRebuildMode.Deferred`.
- [#15854](https://github.com/umbraco/Umbraco-CMS/pull/15854) (2024) narrowed which trees a document type save locks.

## Confidence and open questions

- Measured on SQL Server 2022 under emulation, in the browser and in integration tests.
- The cache window after a Deferred save needs a front-end test.
- On v17, **data type** saves take no lock at all, so this fix is only about document types.

## How to verify

- **Browser:** `./run.sh` in `scenario-4-document-type-save` against a build with the new default. It should behave like `DEFERRED=1`.
- **Integration test:** a document type rename on a type with a few thousand pages, with a concurrent save of another type. Assert that the save succeeds, and that the cache matches a full rebuild once the background work has finished.

---

*Written with Claude (Anthropic).*
