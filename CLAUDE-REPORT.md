# Reproducing "Failed to acquire write lock for id: -333"

*A report on [umbraco/Umbraco-CMS#14195](https://github.com/umbraco/Umbraco-CMS/issues/14195), written by Claude (Anthropic) under human direction. Status: work in progress.*

## 1. Summary

`DistributedWriteLockTimeoutException: Failed to acquire write lock for id: -333` is not one bug. On Umbraco 17, we reproduced **four independent ways** to reach it, on SQL Server, all deterministically or near-deterministically:

| # | Route | Bug or design? | Reproduced |
|---|---|---|---|
| 1 | **A long-running holder of the ContentTree write lock.** "Publish with descendants" holds the exclusive lock for the whole branch in one transaction, so any other save that waits longer than the 5 s write timeout fails. The work grows **linearly with pages and properties** (section 6). | Design (a lock span that grows with the branch, against a fixed 5 s timeout) | 10/10 at 556 nodes in an integration test; the failure rate grows with branch size; reproduced in a browser against a stock 17.8.3 site |
| 2 | **An abandoned transaction.** When a scope is disposed out of order, `Scope.Dispose` throws *before* it ends the outermost scope's transaction. The session is left `sleeping` with an open transaction, holding the lock, and every save fails until something reclaims the connection or someone runs `KILL`. A common extension pattern triggers it: a handler for a cancellable notification ("-ing") that forks work without suppressing execution-context flow. | Bug | 10/10 in an isolated test; 17/20 through the real Management API save; reproduced in a browser |
| 3 | **Read-to-write upgrade deadlocks.** Several routine actions take the ContentTree (or media) read lock and later upgrade it to write, in one transaction: unpublish, publish with descendants, and **trash, delete, move and copy** through the editing services. Two of them running together deadlock. Anything that stalls between the read and the write turns the deadlock into the -333 timeout. | Bug (the same shape was fixed for `PublishAsync` in `30a57dd5f55`) | 10/10 to 20/20 under a barrier; with natural timing, 39/200 for two unpublishes and 10/10 for two trashes or two moves (only when the item is not in the repository cache); bystander saves hit -333 in 3/10 runs, and an upgrader stalled between its read and its write makes the other one fail with -333 10/10 |
| 4 | **A long-running holder of the ContentTree *read* lock.** After any change that refreshes a whole branch (sorting a folder's children, publishing with descendants, unpublishing, moving), the URL alias cache is reloaded by loading **every page of the branch one at a time inside one transaction** that holds the read lock. Saves wait behind it. On a load-balanced site, **every server** runs it. | Design (a cache-only reload in one transaction, growing with the branch) | 10/10 at 2,000 pages × 32 properties in an integration test, with the reload alone; reproduced in a browser against a stock 17.8.3 site by sorting a 3,000-page folder |

Routes 1 and 4 are two examples of a general shape: **one transaction holds the ContentTree lock while it works through content whose size depends on the site**. Two more holders of that shape reproduce the error in a browser (section 3.7):
- saving a **document type** used by many pages (write lock);
- a server's **start-up after a deployment** that changes its URL segment providers (read lock, blocking editors on the other servers).

Two behaviours make all four worse. **New readers queue behind a waiting writer**, so the content tree stalls along with saves. And the stack trace points at whatever first touched the database, **not at the holder**.

The symptoms reported in the issue map onto these routes:

| Reported symptom | Route |
|---|---|
| "Worse on large sites and small Azure tiers; a bigger tier helps" | 1 and 4 |
| "A sleeping session blocks everything, and `KILL` fixes it at once"; "it comes and goes" | 2 (a healthy long holder in routes 1, 3 and 4 also looks `sleeping`, but clears on its own: section 3.5) |
| "Intermittent, sometimes it takes three attempts" | 1, 3 and 4 |
| Errors in bursts after someone sorts, moves, publishes or unpublishes a large folder, even on a server where nobody did anything | 4 |
| Errors while someone saves a document type | 3.7 (document type saves) |
| Errors after a deployment, or at start-up on big sites | 3.7 (start-up work) |

A **Playwright runner against a default installation** (the published 17.8.3 packages, SQL Server 2022) shows routes 1, 2 and 4, and both holders of section 3.7, through the back office, with controls (section 4).

## 2. Background: how the lock works (v17)

- **The lock.** `umbracoLock` row `-333` is the ContentTree lock. The SQL Server implementation (`src/Umbraco.Cms.Persistence.SqlServer/Services/SqlServerDistributedLockingMechanism.cs`) takes a read lock with `SELECT … WITH (ROWLOCK, REPEATABLEREAD)` and a write lock with `UPDATE … WITH (ROWLOCK, REPEATABLEREAD)`, both after `SET LOCK_TIMEOUT`. Under `REPEATABLEREAD`, a shared lock lives until the **transaction** ends, not until the statement ends.
- **The timeouts.** The read-lock default is **1 minute** and the write-lock default is **5 seconds** (`GlobalSettings`).
- **Lock acquisition is lazy.** `scope.ReadLock`/`WriteLock` queue the lock, and the first database access takes it. Child scopes share the outermost scope's transaction, so a read lock taken inside a child scope is held until the outermost scope commits.

## 3. Findings

The code locations are at `umbraco/Umbraco-CMS` `v17/dev` @ `19d304a31e5` (17.10.0-rc), unless stated otherwise. The demonstrations in section 4 use the published **17.8.3** packages, where the relevant code is the same (section 7).

### 3.1 Route 1: publish with descendants holds the write lock for the whole branch

- **The path.** `ContentPublishingService.PublishBranchAsync` opens a scope (`ContentPublishingService.cs:345`), and `ContentService.PublishBranch` takes `WriteLock(ContentTree)` (`ContentService.cs:2489`) and publishes every descendant in that one transaction. The back office runs this as a background long-running operation, so the editor who started it, and every other editor, keep working while it holds the lock.
- **Measured** on SQL Server 2022 under emulation, with branches whose pages all had pending edits:

  | Branch | Nodes | Exclusive lock span | Concurrent save on an unrelated page |
  |---|---|---|---|
  | Category | 11 | 0.33 s | — |
  | Section | 111 | 1.87 s | waited 1.4–3.3 s, then saved (0/10 failures) |
  | Site | 556 | 9.3 s alone; 9.6–45 s with a waiter | **failed with -333 after 5.0 s, 10/10** |

  The span grows linearly at about **17 ms per node** on this emulated server, crossing 5 s at roughly 300 nodes. Readers queue behind it too (section 3.5).
- **Fix measured** (scratch copy): commit the branch in small batches, each in its own transaction. The longest exclusive hold fell from 9.6–45 s to **0.23–0.36 s**, a concurrent save completed in 15–178 ms (0/3 failures), and the total publish time didn't change. The trade-off is atomicity: if a page fails part-way, the earlier batches stay published.
- **After the commit,** the same publish also refreshes the branch's caches, and one of those refreshes holds the ContentTree **read** lock for a further time that grows with the branch. That is route 4 (section 3.4).

### 3.2 Route 2: out-of-order scope disposal abandons the transaction

- **The mechanism.** `Scope.Dispose` (`src/Umbraco.Infrastructure/Scoping/Scope.cs:431`) throws "being disposed is not the Ambient Scope" at `:454`, **before**:
  - `Locks.ClearLocks` (`:458`);
  - `DisposeLastScope()` (`:485`), which would commit or abort the transaction (`:629`/`:633`) and dispose the database (`:643`).

  So an outermost scope whose transaction holds the ContentTree lock never ends that transaction. Concurrent child flows that share the parent's **non-empty** ambient scope stack (`AmbientScopeStack.cs:59`–`:69`) dispose out of order. The empty-stack case was fixed in `89bfe9dda37`.
- **Isolated test, 10/10:**
  - the session is left `sleeping`, `open_tran = 1`, holding the lock on -333;
  - every later save of an unrelated document fails with `Failed to acquire write lock for id: -333` after 5.0 s;
  - `KILL` releases it at once;
  - left alone, it lasted about 100 s, until connection-pool pressure reclaimed the abandoned connection; in other runs, from about 38 s to over 2 minutes.
- **Lost writes.** If the code that hit the exception carries on, later scopes join the never-committed transaction, and their apparently successful saves are lost when the session finally dies.
- **What triggers it.** No trigger was found in core code alone. Three candidates were checked: `IMediaPermissionAuthorizer` (core overrides the default method), `ApiPublishedContentCache` (creates no scope) and `BatchMemberTypesController` (its tasks never interleave). The trigger is **extension code**: a handler for a **cancellable "-ing" notification** (`ContentSaving`, `ContentPublishing`, …), which runs inside the locked scope, that starts scope-creating work without `ExecutionContext.SuppressFlow()`. "-ed" handlers (`Saved`, `Published`) run after the commit and are safe.
- **Through real entry points:**

  | Entry point | Result |
  |---|---|
  | An editor's save (`PUT /umbraco/management/api/v1/document/{id}`, full HTTP pipeline) with a `Task.WhenAll` fork in a `ContentSaving` handler | leaked **17/20** |
  | The same, with a fire-and-forget fork | leaked **18/30** (a race: the fork must create its scope before the save commits) |
  | Request-end clean-up (`HttpScopeReference`) | **rescues nothing**: it saw no ambient scope in any leaking request |
  | The scheduled-publishing job with a fork on `ContentPublishing` | abandoned in **6/10** runs. In all six, the publish, the cache instructions and the job's `IsRunning = false` were silently lost, and every later distributed-job tick failed on lock -347, so **all distributed jobs stalled** |
  | Controls (`SuppressFlow`, the same fork in a `Saved` handler, no handler) | **0/14** |

- **What the editor sees.** The triggering save often returns HTTP 500 "Unknown error", because `ContentEditingService` logs and swallows the exception. Every save after it fails with -333.
- **Fixes:**
  - **In the handler:** `SuppressFlow`, or moving the work to a "-ed" handler (0 leaks).
  - **In the product:** make the error path fail safe. When `Scope.Dispose` finds it is not the ambient scope, release this scope's locks and, for the outermost scope, abort the transaction and dispose the database **before** throwing. A version of this measured 0/5 leaks, and the next save took 5–8 ms.

### 3.3 Route 3: read-to-write upgrades deadlock with each other

- **The paths.** Unpublish (`ContentPublishingService.cs:419`–`:420`: `GetById` takes S on -333 in the outer transaction; later `ContentService.Unpublish` takes X at `ContentService.cs:1634`) and publish-with-descendants (`:345`–`:346` S, then `:365` → X at `:2489`). Commit `30a57dd5f55` fixed this exact shape for `PublishAsync`, by taking the write lock first. These two paths were not changed.
- **Measured:**
  - an upgrader against a plain save does **not** deadlock (0/20 with a barrier, 0/200 natural): the save holds no lock while it waits, so the upgrader's conversion is granted first;
  - two upgraders **do** deadlock: 20/20 and 10/10 with a barrier, and **39/200** for two concurrent unpublishes with natural timing. The victim gets SQL error **1205**.
  - a plain save caught behind the cycle waits for the deadlock monitor (which wakes about every 5 s when the server is quiet). It failed with **-333 in 3/10** runs when it had been waiting about 1 s before the cycle formed.
- **Fix measured:** take the write lock on the outer scope first (as `30a57dd5f55` does). The deadlock went from 20/20 to 0/10, and the other side queued and finished in 26–57 ms.
- **The same shape in the editing services.** `ContentEditingServiceBase` loads the item and then trashes, deletes, moves or copies it, in one outer scope:
  - trash and delete: `:368`–`:409`, loading with `ContentService.GetById` (S at `ContentService.cs:664`), then `MoveToRecycleBin` (X at `:2865`) or `Delete` (X at `:2705`);
  - move and restore: `:430`–`:469`, then `Move` (X at `:2959`);
  - copy: `:487`–`:503`, then `Copy` (X at `:3286`).

  Media uses the same base class, on the media tree lock (-334). Members do too, for back-office deletes (-335). None of these paths goes through the content admission gate added on `v17/dev`.
- **Measured** with two editors acting on **different** items at the same moment:

  | Pair | Deadlocks (SQL error 1205) |
  |---|---|
  | Trash + trash (content) | **10/10** (barrier and natural timing) |
  | Move + move (content) | **10/10** |
  | Trash + unpublish, move + unpublish | **10/10** each |
  | Trash + trash (media, lock -334) | **10/10** |
  | Trash + trash, item already in the repository cache | **0/10** |

  - **The cache decides it.** `GetById` takes the read lock only when it misses the repository cache. An item that nobody has opened in the last 5 minutes, a bulk action from a list view, or a change made on another server leaves the entry cold. This is why the failures are intermittent.
  - **Where -333 comes from.** The victim usually gets SQL error 1205 (deadlock), not -333. When SQL Server's deadlock monitor was idle, the waiter timed out first and got `Failed to acquire write lock for id: -333` (1/10). Bystander saves waited up to about 3.6 s, and readers up to 4.3 s, behind the pending conversion.
  - **A stall turns it into -333 every time.** When anything pauses an upgrader between its read and its write (in our test a barrier; on a site, for example, a slow handler for a cancellable notification), the other upgrader's conversion simply waits. There is no deadlock for SQL Server to break, so it fails with **`Failed to acquire write lock for id: -333.` in 10/10** runs. Meanwhile the stalled session shows as **`sleeping` with an open transaction, holding S**: the signature reported in the issue.
- **Fix measured** (scratch copies of trash, move and media trash): queue the tree write lock in the outer scope before the first read. Deadlocks went from 10/10 to **0/10**, a bystander save took 19–37 ms, and concurrent readers took a median of 16–18 ms (before: up to 4.3 s).
- **Checked and not upgraders:** version clean-up (its read and its write run in separate scopes, and it queues the write lock first) and core's rollback (it reads before opening its scope).

### 3.4 Route 4: a branch cache reload holds the read lock, on every server

- **The path.** After any change that refreshes a whole branch, `ContentCacheRefresher` runs on `TreeChangeTypes.RefreshBranch` (`ContentCacheRefresher.cs:409`–`:413`) and calls `DocumentUrlAliasService.UpdateAliasCacheWithDescendantsAsync` (`DocumentUrlAliasService.cs:422`).
  - That method opens **one** scope (`:424`), gets the keys of the branch root and all its descendants, and for each one calls `ContentService.GetById` (`:451`).
  - Each `GetById` takes `ReadLock(ContentTree)` in a child scope, which joins the outer transaction. So **S on -333 is held from the first page until the last one has loaded** (`:437`).
  - The reload only fills an in-memory cache. It writes nothing.
- **Always a cold cache.** The refresher clears the branch from the repository cache first (`ContentCacheRefresher.cs:225`–`:229`). So every page goes to the database: three queries per page.
- **Ordinary actions trigger it** (`ContentService.cs` at `v17/dev`):
  - publish with descendants (`:2587`);
  - the first publish of a page (`:2041`);
  - any unpublish (`:1992`);
  - moving to the recycle bin (`:2888`), moving and restoring (`:3001`–`:3011`), and copying (`:3405`);
  - **sorting a folder's children by a field** (`:3581`–`:3587`, reached through **Sort children → Sort by field**).

  A drag-and-drop sort ("Sort individually") takes a different path that saves each child and does not trigger the reload. A plain save does not trigger it either.
- **On every server.** A load-balanced site's other servers run the same refresher when they process the cache instruction (`InstructionProcessJob` → `CacheInstructionService` → `ContentCacheRefresher`), each in its own transaction. Read locks are compatible with each other, so the holds of several servers **overlap**, and a save must wait for all of them. With three servers whose polling was 0.5 s apart, the combined hold was **1.66 times** one server's. A server where nobody did anything can therefore block saves made anywhere.
- **Measured** with the reload alone, as another server would run it (SQL Server 2022 under emulation):

  | Properties per page | Read-lock hold | Crosses 5 s at about |
  |---|---|---|
  | 8 | 38 ms + **2.22 ms × pages** (R² 0.999) | 2,235 pages |
  | 32 | **2.94 ms × pages** (R² 0.999) | 1,700 pages |

  - The hold is set by database round trips: three per page, about 0.75–1.0 ms each here. Extracting the aliases takes under 0.2 % of the time. So on faster hardware the threshold moves to larger branches in proportion to the round-trip time.
  - **At 2,000 pages × 32 properties**, a save of an unrelated page started 200 ms into the reload failed with **`Failed to acquire write lock for id: -333.` in 10/10 runs**. In every run the DMVs named the reload's own session as the blocker. It was mostly `sleeping` between queries, and its last statement was a read of `cmsPropertyType`, `umbracoPropertyData` or `umbracoDocument`.
- **Fix measured** (scratch copy): load the branch in bulk, as `UpdateUrlSegmentCacheWithDescendantsAsync` already does next to it (`DocumentUrlService.cs:663`–`:675`), inside the same scope.
  - The hold at 2,000 pages × 32 properties fell from 5.8–6.0 s to **0.70 s** (6,003 statements → 9).
  - The resulting alias cache was **identical** on every page.
  - Loading in pages, each in its own short transaction, would bound the hold whatever the branch's size. The reload is cache-only, so it needs no consistent snapshot across pages.
- **History.** The cache-only reload path was introduced in `b87d519bf28` (#22890, May 2026). It is in 17.8.3.
- **The open pull request [#24987](https://github.com/umbraco/Umbraco-CMS/pull/24987)** moves the URL **segment** writes into the content transaction, so they commit with the publish. We emulated its placement in an integration test.
  - It adds 2 statements and about **1 ms per page** to a branch publish's write lock: the 5 s crossing at 8 properties moves from about 280 to about 268 pages, within the run-to-run spread. A single save goes from a 7 ms to a 9 ms median.
  - The URL rows now commit with the publish, where today they are written 0.3–1.8 s after it.
  - It does **not** change this alias reload, which remains the larger read-lock holder after a branch publish. Proposed fix 1 addresses it separately.

### 3.5 Behaviours that amplify all four

- **Readers queue behind a waiting writer (10/10).** While one transaction holds S and a save waits for X, SQL Server queues **new** S requests behind the waiting X. So one long holder plus one waiting save stalls every content read: the content tree stops loading. Reads don't fail, because of the 60 s read timeout.
- **"Sleeping" isn't proof of an abandoned transaction.** A healthy holder between its own round trips shows as `sleeping` with an open transaction in most samples. An abandoned one shows a transaction age that keeps growing **while its last statement never changes**, and it outlives the work that opened it.
- **Misleading stack traces.** Locks are taken lazily, so the trace shows whatever touched the database first inside the failing save, not the holder.
- **A longer write timeout trades failures for stalls.** With `DistributedLockingWriteLockDefaultTimeout` at 20 s or 60 s, the saves of scenarios 1 and 3 no longer failed; they waited 9–13 s instead. Back-office reads stalled longer, though: 8–11 s, against 4.5–9 s at 5 s, because they queue behind a writer that now waits longer. Public reads (the Delivery API) take no content lock and stayed at a 2–3 ms median throughout.

### 3.6 Checked, and not a strong cause on v17

- **Thread-pool starvation, in one process (on `v17/dev`).** [#24292](https://github.com/umbraco/Umbraco-CMS/pull/24292) (`3eacd132e68`) describes a cause where many simultaneous saves use up the thread pool, so short lock holds stretch past 5 s. It admits one save at a time per process, and removes the thread-pool hops under the lock.
  - On `v17/dev`, which has that change, 64 simultaneous saves on 2 CPUs with a minimal thread pool failed **0 times** (0/10 bursts, about 7,100 saves), whether they went through the new admission gate or around it. The write-lock hold stayed at a 6–8 ms median.
  - A starved pool queued 55–107 work items, but that kept requests waiting **before** they reached the lock. Only 7–9 sessions waited on -333 at once.
  - Raising the minimum thread count, the workaround suggested for older versions, didn't change the failure rate here. It let all 64 saves wait on the lock at once, and median latency rose to 0.7–1.3 s.
  - **Not tested:** 17.8.3, which doesn't have the change, and a site with a distributed (L2) cache. This finding says nothing about either.
- **Data type saves take no lock on v17**, whatever is changed: configuration, the property editor, the value storage type, or a block list's allowed blocks. Their transaction writes three rows, and the refreshers after it clear in-memory caches only. At 1,000 and 4,000 pages, 0 of 30 concurrent saves waited. On v13, the data type cache refresher took the ContentTree read lock while NuCache rebuilt its content types (`PublishedSnapshotService.cs:261`–`:283` at `release-13.5.0`), which is the likely source of the thread's data type reports.
- **Version clean-up** (`ContentVersionService`) is **off by default in v17** (`ContentVersionCleanupPolicy.EnableCleanup = false`). When enabled, it deletes in groups of up to 2,000 versions, each in its own transaction with the ContentTree write lock. At 8 properties per version, one group held the lock for 0.5–0.65 s (about 16,000 property rows), and a concurrent save waited under 1 s (0/10 failures). The span grows with property rows per group: see section 6.2. Selecting the versions to delete takes no lock on -333.

### 3.7 Two more long holders: document type saves and start-up work

**Document type saves (write lock).** `ContentTypeServiceBase.InternalSaveAsync` takes `WriteLock(ContentTree, ContentTypes)` (`ContentTypeServiceBase{TRepository,TItem}.cs:993`, `ContentTypeLocks.cs:29`). In the same transaction it does two things:
- it moves every page's data when a variation changes (`ContentTypeRepositoryBase`);
- with the default `ContentTypeRebuildMode = Immediate`, it rebuilds the published-cache rows of every page of the type (`CacheRefreshingNotificationHandler` → `DocumentCacheService.Rebuild`).

Which edits rebuild: renaming the type's or a property's alias, changing a variation, or removing a composition. Adding or removing a property doesn't. A composition multiplies the work by every page of every type that uses it.
- **Measured:** about 0.8 ms per page for a property rename, 1.35 ms for a type-and-property variation change, and 0.6 ms for the type's variation alone. In the browser, turning on "vary by culture" for a type with 12,000 pages held X for **7.8 s**, and a save of a page of **another** type failed with -333. At 6,000 pages the hold was 3.5 s, and nothing failed.
- **Mitigation, already shipped:** `Umbraco:CMS:Cache:ContentTypeRebuildMode = Deferred` moves the rebuild after the commit. The same edit then held X for **0.4 s**, and 0 of 20 saves failed.

**Start-up work (read lock).** Several initialisers and background jobs take the ContentTree read lock for a time that grows with the site:
- **URL rebuild at start-up.** `DocumentUrlService.InitAsync` compares the stored list of URL segment providers (`UmbracoUrlGeneration`) with the current one. When they differ, it loads every document under S, held until the initialisation ends (`DocumentUrlService.cs:300`–`:340`, `:365`). This happens after a deployment that adds or removes a provider. It also follows the `V_15_0_0` and `V_17_3_0` upgrade migrations, which reset the stored value; that part is from the code only. Subscribers skip it.
  - In the browser, with 20,000 pages and two servers, redeploying site 1 with one extra (inert) provider held S for **6.2–6.7 s**, and an editor's save on **site 2** failed in both runs. The same redeployment with no provider change caused no rebuild, and nothing failed.
  - In integration tests at 21,045 documents the hold was 7–26 s, and 10/10 runs failed a save.
- **Examine index population.** After a cold boot (a new server, a pruned or missing last-synced instruction, or more than `MaxProcessingInstructionCount` = 1,000 pending instructions), or whenever an index is empty, every index is rebuilt in the background about a minute after start. It reads pages of `Umbraco:CMS:Indexing:BatchSize` (10,000) documents, each page under S (`ContentIndexPopulator.cs:282`/`:313` → `ContentService.cs:979`).
  - A quiet server held each page for 2.4–3.6 s, and nothing failed in the browser. A busy one held it for 5–18 s, and 5 of 10 integration runs failed a save.
  - `BatchSize = 2,500` held about 1 s per page, and no save failed.
- **`cmsContentNu` rebuild at start-up**, when the serializer changes: one transaction over every document, 24–54 s at 21,045 documents, 10/10. This is in integration tests only. At 17.8.3 this rebuild took no lock; it deadlocked publishes instead (`adbebfde1a3` added the lock).
- **A server catching up** on cache instructions runs the route 4 reload for each `RefreshBranch`. For a 4,209-page site that took 13–46 s, and 10/10 runs failed a save.

A warm restart that triggers none of these held S for at most 0.75 s.

## 4. Reproducing it in a browser

**Each scenario has its own self-contained directory, which you run with one command:**

| Directory | Shows | Custom code at runtime |
|---|---|---|
| [`scenario-1-publish-with-descendants/`](scenario-1-publish-with-descendants/) | Route 1: "Publish with descendants" locks out every other editor | None: the extension only seeds data |
| [`scenario-2-abandoned-transaction/`](scenario-2-abandoned-transaction/) | Route 2: a sleeping session holds the lock until it is killed | One package-style handler |
| [`scenario-3-sort-children/`](scenario-3-sort-children/) | Route 4: "Sort children" of a large folder holds the **read** lock while the alias cache reloads; with `INSTANCES=2`, the other server's reload blocks saves | None: the extension only seeds data |
| [`scenario-4-document-type-save/`](scenario-4-document-type-save/) | Section 3.7: saving a document type used by 12,000 pages holds the **write** lock; `DEFERRED=1` is the shipped mitigation | None: the extension only seeds data |
| [`scenario-5-start-up/`](scenario-5-start-up/) | Section 3.7: a server redeployed with a changed URL segment provider list rebuilds every URL at start-up under the **read** lock, blocking an editor on the other server | One inert URL segment provider, standing in for a package (it never supplies a segment) |

Each directory has a `docker-compose.yml` (SQL Server 2022, the site, and a Playwright runner on an internal network) and a `run.sh`:
- `./run.sh` reproduces the issue;
- `./run.sh control` runs the same site and steps without the trigger.

Each run starts from a clean database and writes a report with the verdict, every save's result, the SQL Server lock evidence, the errors from the site's log, and screenshots. See each directory's README.

### Set-up

- **A default site.** `dotnet new umbraco` from the published **Umbraco 17.8.3** packages, on **SQL Server 2022** in its own container, with an unattended install. On an isolated container network, with no internet access.
- **A small demo extension** (`WriteLockLookKitDemo.cs`), compiled into the site. Every switch is **off unless enabled** by an environment variable, so the same image is also the control:
  - *Seed pages:* create N pages with deterministic generated text (Bogus, seeded per page), and optionally one pending draft edit on every page. A second back-office user is created in the built-in Editors group. Scenario 3 seeds one folder of N published child pages with P properties each (3,000 × 32 by default), one in ten with URL aliases.
  - *Fork handler (scenario 2 only):* a `ContentSavingNotification` handler, for pages in one site only. It starts background work that opens a scope, **without** suppressing execution-context flow, and waits until that work has opened its scope before returning. The wait makes the race deterministic for the demonstration; in our measurements it is a race won 40–85 % of the time without it. **This is demonstration code, not a recommended pattern.**
- **A Playwright runner** drives two editors, each in their own browser session and user account. A SQL Server diagnostics query (`sys.dm_tran_locks`, `sys.dm_exec_sessions`, `sys.dm_tran_active_transactions`) records who holds -333 during each step.

### Scenario 1: no custom code at runtime (route 1)

Set-up: 600 seeded pages, each with a pending draft edit; the fork handler **off**.

1. Editor A opens the site root and chooses **View more options → Publish with descendants → confirm**.
2. While the publish runs (600 pages published over about 9 s on this server), the diagnostics show the publish's session holding **X on -333**, with editor B's save waiting behind it.
3. Editor B saves an unrelated page in another site → **HTTP 500 after 6.8 s**. The site log shows `SqlException: Lock request time out period exceeded` → **`DistributedWriteLockTimeoutException: Failed to acquire write lock for id: -333.`**

### Scenario 2: one package-style handler (route 2)

Set-up: the fork handler **on**.

1. Editors A and B each have a page open and edited.
2. Editor A saves. → HTTP 500. The log shows `The Scope … being disposed is not the Ambient Scope …`.
3. The diagnostics show a session that is **`sleeping`, with an open transaction, holding X on -333**.
4. Editor B saves an unrelated page in another site. → **HTTP 500 after 6.6 s**: **`Failed to acquire write lock for id: -333.`** The back office shows "An error occurred: Unknown error".
5. `KILL` the sleeping session, and editor B saves again. → **HTTP 200.**

### Scenario 3: no custom code at runtime (route 4)

Set-up: a folder, "WriteLockLookKit News", with 3,000 published child pages of 32 properties each.

1. Editor A opens the folder and chooses **… → Sort children… → Sort by field → Name, Descending → Sort**. The new order is stored in one quick update under a short write lock. Then, still inside A's request, Umbraco refreshes the branch's caches. The whole request took 24 s on this server.
2. Meanwhile, editor B keeps saving an unrelated page in another site, about once a second. The first 9 saves succeed in about 0.3 s each.
3. B's 10th save arrives as the alias reload starts. → **HTTP 500 after 5.3 s**, with **`Failed to acquire write lock for id: -333.`** in the site log. The diagnostics, sampled about once a second, show A's session holding **S on -333** for about 8 s, mostly `sleeping`, with single-page reads of `umbracoPropertyData` and `umbracoDocument` as its last statements, and B's session waiting for X behind it.
4. B's next saves, and the one after the sort, return **HTTP 200**.

**With two servers** (`INSTANCES=2`): after A's sort request had returned on site 1, 2 of B's 17 saves on site 1 failed with -333. The DMVs show the session holding S on -333 belonged to **site 2**, which nobody was using; it was reloading the alias cache after processing the sort's cache instruction.

### Scenario 4: no custom code at runtime (section 3.7)

Set-up: 12,000 published pages of one 8-property document type, in sections of 100, and 200 pages of a second type.

1. Editor A opens the document type's **Settings**, turns on **Allow vary by culture**, and saves.
2. Editor B saves a page of the **second** type at the same moment. → **HTTP 500 after 5.9 s**, `Failed to acquire write lock for id: -333.` The DMVs show A's session holding **X on -333** for 7.8 s.
3. With `ContentTypeRebuildMode = Deferred`, the same edit held X for 0.4 s, and all 20 of B's saves succeeded.

A's own request took about 4 minutes (3.5 with `Deferred`), nearly all of it after the commit, in short transactions that block no one.

### Scenario 5: one inert URL segment provider (section 3.7)

Set-up: 20,000 published pages; two servers on one database.

1. Editor B saves a page on **site 2** about every half second.
2. Site 1 is redeployed with one more URL segment provider. At start-up it logs `Rebuilding all document URLs.` and holds **S on -333** for 6.2–6.7 s.
3. One of B's saves on site 2 fails with -333 in each run (1 of 281, 1 of 282). The DMVs name site 1's session as the blocker.
4. Control: the same redeployment with no provider change. There was no rebuild, and all 285 saves succeeded.

The same scenario's `join` and `cold` modes show the Examine rebuild (2.4–2.8 s per page here, no failure), and the effect of a smaller `BatchSize`.

### Readers

Scenarios 1, 3 and 4 also run a third back-office session (reader C), which reads the content tree and an uncached page once a second, and anonymous Delivery API requests every 250 ms. During every hold, back-office reads stalled for up to the length of the hold (4.5–11 s). Public reads did not, because they take no content lock.

### Control

The same image and runner with the handler off and no publish, sort or document type save running: every save returns HTTP 200, and nothing holds -333.

## 5. How the investigation was run

- **Isolated agents.** AI agents (Claude Code) did the code tracing and wrote the experiments. Each experiment ran in its own isolated container, with its own copy of the repository, its own **SQL Server 2022** instance and no internet access. Each agent was given one hypothesis and asked to test the mechanism, not just the outcome. Several analyst predictions were **refuted** this way (for example, "an upgrader deadlocks with a plain save"), and the findings above reflect what was measured.
- **Tests.** Integration tests ran on SQL Server, not SQLite (the SQLite locking mechanism is different), with production-like caches enabled. Concurrent actors ran on separate threads with execution-context flow suppressed, so the tests didn't create the scope-sharing bug by accident.
- **Evidence.** It came from SQL Server's dynamic management views (blocking session, its status, the age of its transaction, and its lock mode on the -333 key), plus Umbraco's own logs.
- **Data.** All test content was generated deterministically (Bogus, seeded per node) through Umbraco's own services. Derived data (published cache rows, URLs) was rebuilt with Umbraco's rebuild services.
- **Test databases.** Besides data generated inside each test, two seeded SQL Server databases were built once and restored per test:
  - one of 1,000 pages;
  - one of 20,000 pages (21,045 documents, 52,090 versions, about 400,000 property rows, with version history dated back).

  These were used for start-up, upgrade and clean-up measurements.
- **Browser scenarios.** Each scenario starts a default site from the published 17.8.3 packages, from a clean database on every run.
  - Playwright drives separate back-office users, each with its own demo account: a second sign-in by the same user ends the first back-office session.
  - `run.sh` samples the lock views about once a second. A verdict counts as "reproduced" only if a save failed with -333 **and** the lock evidence named the expected holder.
  - Each has a control mode.
- **Readers.** In scenarios 1, 3 and 4, a third back-office session reads the content tree and an uncached page once a second, and anonymous Delivery API requests run every 250 ms. That measures who else stalls during a hold.
- **Two servers.** Scenarios 3 and 5 can start a second site container on the same database, with Umbraco's default load-balancing set-up (elected roles, cache instructions in the database). Both containers share one host, so this shows the mechanism, not production capacity.
- **Re-checking.** Every finding was checked against the source before it was used. Where a later run contradicted an earlier conclusion, the conclusion was corrected: for example, the attribution of a post-publish read lock, and a suspected start-up confound.
- **Host.** An Apple-silicon Mac. SQL Server's container image is x86, so it **runs under Rosetta emulation**. Absolute timings are therefore slower than native, and noisier. Verdicts rest on blocking evidence (who waits on whom, and for how long relative to the 5 s timeout), and on statement and row counts where the scaling study needs hardware-independent numbers.

## 6. Scaling: is it size-driven?

### 6.1 Publish with descendants: yes, linearly (measured)

Branches of N pages (25–400), with P properties per page (8 or 32; textstring, textarea and rich text in the ratio 3 : 3 : 2), every page with a pending edit, each published with descendants. Measured on SQL Server 2022 under emulation, with 3 runs per point (10 at the thresholds). During each publish, a second editor saved an unrelated page about once a second.

![The work done while holding the lock grows in a straight line](charts/3-work-inside-lock.png)

**The work inside the locked transaction is exactly linear in pages.** These counts don't depend on hardware:
- **SQL commands per page = 17 + P/2.** That's 21.1 at P = 8 and 33.1 at P = 32; against N, the fit has R² = 1.000.
- **Rows written per page = 11 + 2P.** That's 27 at P = 8 and 75 at P = 32.

**The exclusive lock span follows the counts:**

| P | N = 25 | 50 | 100 | 150 | 200 | 300 | 400 |
|---|---|---|---|---|---|---|---|
| 8 | 0.3–0.4 s | 0.7 s | 1.4 s | — | 3.1–3.6 s | 4.5–8.5 s | 6.2–8.6 s |
| 32 | 0.5–0.7 s | 1.2–1.3 s | 2.4–2.6 s | 3.7–4.1 s | 5.1–5.9 s | — | 11.3–17.4 s |

![The bigger the branch, the longer everyone else is locked out](charts/1-lock-time.png)

On this server, the span is about **N × (12.8 ms + 0.6 ms × P)**. Value size barely matters: 8 KB rich-text bodies added about 6 % to the span, with identical counts.

**So the error becomes more frequent as content grows:**

| P | Crosses 5 s at about | Second editor's saves failing with -333 |
|---|---|---|
| 8 | 300 pages | 0 below the threshold; 1/10 at N = 300; **17/49** at N = 400 (every one of 10 runs had a failure) |
| 32 | 175 pages | 0 below the threshold; **5/35** at N = 200, right at the threshold; **7/21** at N = 400 |

![More content means more failed saves](charts/2-failed-saves.png)

Below the threshold, no save failed (0 of 54). Above it, every run produced failures, and the failing share grows with the branch.

**The mechanism, tested:** a save fails exactly when its write-lock request arrives with more than 5 s of the hold still to run, that is, within the first (span − 5 s). Comparing each save's arrival time against that margin predicted the outcome in 9 of 10 runs at the threshold.

**On faster hardware** the per-page constant is smaller, so the threshold moves to larger branches. The linear law, and the 5 s cliff it runs into, stay the same.

**Fix, measured:** publishing the same 400 pages one section (≤ 50 pages) per transaction cut the longest hold to 1.1–1.4 s, and 0 of 71 concurrent saves failed.

![Publishing in smaller batches removes the failures](charts/4-batched-fix.png)

*The charts are drawn from the measurements in this section.*

### 6.2 Version clean-up and single saves: linear too, but below the limit at realistic sizes

**Version clean-up.** One delete batch (2,000 old versions, in one transaction with the ContentTree write lock) runs only **8 SQL statements** whatever its size, so its lock time depends on how much data those statements delete:

| Per version | Property rows deleted in one batch | Exclusive lock span |
|---|---|---|
| 8 properties | 16,000 | 0.31–0.56 s |
| 32 properties | 64,000 | 1.00–1.30 s |
| 32 properties + a 10-item block list | 66,000 | 1.07–1.24 s |
| 32 properties, large rich text (2–8 K characters) | 64,000 | 1.44–3.10 s |
| 64 properties | 128,000 | 2.21–3.07 s |

- **Linear in property rows per batch:** about **19 ms per 1,000 rows** on this server (R² = 0.91). A block list adds one row per version (its items are stored in that one row), and large values add some time.
- **Crossing 5 s** would take about **264,000 rows in one batch**: roughly 130 properties per version, or 4 cultures × 32 culture-variant properties, or about 150,000 rows with large rich text.
- **No failures in the measured range.** At 64 properties, a concurrent save waited 1.9–2.7 s behind the clean-up's `DELETE` and then succeeded, in 10 of 10 runs.
- **Smaller batches help:** batches of 500 versions cut the longest hold from about 1 s to about 0.4 s at 32 properties, for the same total time.

![Version clean-up: the lock time grows with the amount of data deleted](charts/5-cleanup.png)

**A single document's own save** also grows linearly: a publish does about 17 + P/2 statements, and takes about 0.28 ms per row written. But one document stays far from the limit. With production-like caches, a publish took 21–114 ms up to 128 properties (and up to about 300 ms without caches). Crossing 5 s would need about 18,000 rows in one document. Single saves don't cause the error; they just join the queue behind a long holder.

**Conclusion of the scaling study.** Every long holder of the ContentTree lock measured here does work in proportion to the amount of content it touches: pages × properties for branch publishing, property rows per batch for clean-up, and pages in the branch for the cache reload (route 4, section 3.4, which holds the read lock). The error appears when that work outlasts the fixed 5-second write timeout. So the larger the site and the richer its content, the more often it appears.

## 7. Versions and code references

- **The investigation:** `umbraco/Umbraco-CMS` `v17/dev` @ `19d304a31e5` (17.10.0-rc).
- **The browser demonstration:** the published **17.8.3** packages. At `release-17.8.3`:
  - `AmbientScopeStack.cs` and `SqlServerDistributedLockingMechanism.cs` are identical to the investigated commit;
  - `Scope.Dispose` has the same order: it throws at `:447`, before `ClearLocks` (`:451`) and `DisposeLastScope()` (`:478`);
  - `ContentEditingServiceBase` loads and then trashes, moves or copies in one scope, as on `v17/dev` (`:337`–`:378`, `:399`–`:438`, `:456`–`:472`);
  - `DocumentUrlAliasService.UpdateAliasCacheWithDescendantsAsync` (`:388`) has the same single scope around one `GetById` per page (`:417`), called from `ContentCacheRefresher` for `RefreshBranch`;
  - "Sort children → Sort by field" uses the same bulk `ContentService.SortChildren`, which raises `RefreshBranch`;
  - a document type save takes `WriteLock(WriteLockIds)` in `ContentTypeServiceBase{TRepository,TItem}.InternalSaveAsync` (`:853`, lock at `:871`). The published-cache rebuild runs in the same transaction unless the mode is `Deferred` (`CacheRefreshingNotificationHandler.cs:126`–`:133`), and the default is `Immediate` (`CacheSettings.cs:40`);
  - `DocumentUrlService.InitAsync` (`:290`) opens the outer scope at `:299`, and the start-up URL rebuild takes `ReadLock(ContentTree)` in a child scope (`:363`–`:364`);
  - the Examine content populator pages with `GetPagedDescendants` (`ContentIndexPopulator.cs:171`, `:190`; `ContentService.cs:966`), at `IndexingSettings.BatchSize` = 10,000 (`IndexingSettings.cs:12`);
  - not in 17.8.3: `52f9b3035bd`, `adbebfde1a3`, `3eacd132e68` and `326cc3ce500` (below).
- **Related upstream commits:**
  - `30a57dd5f55`: "Content Publishing: Fix deadlocks by acquiring WriteLock at outer scope" (#21105);
  - `89bfe9dda37`: "Scoping: Isolate the ambient scope stacks across execution context flows" (#23492);
  - `7933df2`: "Scoping: Correct WriteLock/ReadLock return behaviour when TimeSpan is passed in" (#23777);
  - `b87d519bf28`: "Cache: Only write to url table on a single server in load balanced environments to remove lock contention" (#22890), which introduced the cache-only alias reload of route 4;
  - `326cc3ce500` (#24317): the same read-then-write deadlock, fixed for member updates on `v17/dev` (not in 17.8.3);
  - `518adf51b03`: "Cache: Add deferred content type rebuild mode with de-duplication" (#22194), which added `ContentTypeRebuildMode.Deferred` (in 17.8.3);
  - `734b3cce2ca`: "Determine urls at save and publish time" (#17033), the origin of the start-up URL rebuild (in 17.8.3);
  - `52f9b3035bd`: "Examine Indexing: Load only the properties an index includes when rebuilding content indexes" (#24264), an opt-in setting (not in 17.8.3);
  - `adbebfde1a3`: "HybridCache: Rebuilding the database cache deadlocks with publishing on SQL Server" (#24551), which added the read lock to the `cmsContentNu` rebuild (not in 17.8.3);
  - `3eacd132e68`: "Load balancing: Admit one request per process into the content write path and remove the thread-pool hops under the ContentTree lock" (#24292) (not in 17.8.3).

## 8. Proposed fixes (for discussion)

Each fix below is described in plain English in its own file: the issue, the rationale, the proposed change, the scenario that demonstrates it, the measured effect, whether it is a bug fix or a design change, trade-offs, today's workaround, compatibility, related upstream work, open questions and how to verify it.

| File | Fix |
|---|---|
| [CLAUDE-PROPOSED-FIX-1.md](CLAUDE-PROPOSED-FIX-1.md) | Load the branch in bulk when reloading the URL alias cache (route 4) |
| [CLAUDE-PROPOSED-FIX-2.md](CLAUDE-PROPOSED-FIX-2.md) | Take the tree write lock before the first read in "load, then change" operations (route 3) |
| [CLAUDE-PROPOSED-FIX-3.md](CLAUDE-PROPOSED-FIX-3.md) | Make `Scope.Dispose` fail safe when a scope is disposed out of order (route 2) |
| [CLAUDE-PROPOSED-FIX-4.md](CLAUDE-PROPOSED-FIX-4.md) | Make `ContentTypeRebuildMode = Deferred` the default (document type saves) |
| [CLAUDE-PROPOSED-FIX-5.md](CLAUDE-PROPOSED-FIX-5.md) | Rebuild document URLs at start-up in pages (start-up work) |
| [CLAUDE-PROPOSED-FIX-6.md](CLAUDE-PROPOSED-FIX-6.md) | Smaller locked pages when Examine rebuilds an index (start-up work) |
| [CLAUDE-PROPOSED-FIX-7.md](CLAUDE-PROPOSED-FIX-7.md) | Publish large branches in bounded batches (route 1) |
| [CLAUDE-PROPOSED-FIX-8.md](CLAUDE-PROPOSED-FIX-8.md) | Name the lock holder when a lock times out (all) |

The summary table:

| Route | Change | Measured effect |
|---|---|---|
| 2 | `Scope.Dispose` fails safe: release the locks and, for the outermost scope, abort the transaction and dispose the database before throwing | 0/5 leaks; the next save took 5–8 ms |
| 2 | Guidance for extension authors: suppress flow around background work in "-ing" handlers, or use "-ed" handlers | 0 leaks |
| 3 | Take `WriteLock(ContentTree)` first on the outer scope in `UnpublishAsync` and `PerformPublishBranchAsync`, as `30a57dd5f55` did for `PublishAsync` | 20/20 deadlocks → 0/10 |
| 3 | The same in `ContentEditingServiceBase` (trash, delete, move, copy), with the tree lock of each content kind (-333 documents, -334 media, -335 members) | 10/10 deadlocks → 0/10; readers 16–18 ms |
| 4 | `UpdateAliasCacheWithDescendantsAsync`: load the branch in bulk (or in pages, each in its own short transaction) instead of one `GetById` per page in one transaction | read-lock hold 5.8–6.0 s → 0.70 s at 2,000 pages; identical cache |
| 3.7 | Make `ContentTypeRebuildMode = Deferred` the default (configuration available today) | write-lock hold 7.8 s → 0.4 s at 12,000 pages; 0/20 failures |
| 3.7 | Rebuild URLs at start-up in pages, each in its own short transaction, outside `InitAsync`'s outer scope | not measured |
| 3.7 | Lower `Umbraco:CMS:Indexing:BatchSize` (for example 2,500), or read index pages without the content lock | longest hold 2.6–18 s → about 1 s; 0/54 failures |
| 1 | Publish branches in bounded batches, each in its own transaction, and raise the branch notifications once at the end | longest hold 9.6–45 s → 0.23–0.36 s |
| all | Log the lock **holder** (session, scope or operation) when a lock times out, and revisit the 60 s / 5 s read/write timeout asymmetry | not measured |

---

*Produced with Claude (Anthropic) via Claude Code, directed and reviewed by a human contributor. The numbers come from experiment runs on 9 and 10 December 2026.*
