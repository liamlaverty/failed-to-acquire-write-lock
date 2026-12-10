# Scenario 3: "Sort children" of a large folder locks out other editors, through a read lock

This scenario reproduces `Failed to acquire write lock for id: -333` ([#14195](https://github.com/umbraco/Umbraco-CMS/issues/14195)) on a default Umbraco 17.8.3 site, with **no custom code running**. One editor sorts the children of a large folder by name. While Umbraco refreshes its caches afterwards, it holds the content **read** lock for several seconds, and another editor's save fails.

Unlike scenario 1, the sort's own write is short. The blocker here is a read lock (S on the `umbracoLock` row -333). A read lock doesn't block other readers, but it does block every save, publish, move or delete that needs the write lock.

## What happens

1. At start-up, the site creates its demo content. A folder, "WriteLockLookKit News", gets 3,000 published child pages, each with 32 properties (one in ten has URL aliases). The site also creates a second editor account. That's the only purpose of `site/WriteLockLookKitDemo.cs`, and it adds no runtime behaviour.
2. Editor A opens "WriteLockLookKit News" and chooses **Sort children… → Sort by field → Name**. Umbraco stores the new order in one quick update, under a short write lock.
3. After that commit, still inside editor A's request, Umbraco refreshes its caches for the whole branch. One of these refreshes reloads the URL alias cache.
   - It loads **every child page, one at a time**, inside **one transaction** that holds the read lock on -333.
   - The repository cache for the branch has just been cleared, so every page is read from the database, about three queries each.
4. Editor B keeps saving an unrelated page in another site, as a busy editor would. Most saves succeed. The save that arrives just as the alias reload starts waits 5 seconds for the lock, then fails with **`Failed to acquire write lock for id: -333.`**
5. Once the sort has finished, editor B saves again, and it succeeds.

The read lock is held for about 3 ms per child page on this machine, so the hold grows in a straight line with the size of the folder.

Other actions refresh a whole branch in the same way:
- publish with descendants;
- unpublish;
- moving, copying, trashing or restoring a page with children.

On a load-balanced site, **every server** runs the same reload when it processes the cache instruction. So a server where nobody did anything can block saves for everyone. This demo runs a single server.

"Sort individually" (dragging items in the sort dialog) takes a different code path, and doesn't run this reload.

## Run it

You need Docker with Compose. The first run builds two images and pulls Microsoft's SQL Server and Playwright images, which takes several minutes. Seeding 3,000 pages takes a few more.

```bash
./run.sh            # the issue: A sorts the news folder by name while B saves
./run.sh control    # the control: B saves with no sort running
SEED_PAGES=6000 ./run.sh   # a bigger folder (use this on fast hardware)
```

Each run starts from a clean database and writes `results/<timestamp>-<mode>/report.md`, with:
- the verdict;
- what each of B's saves returned, and how long A's sort request took;
- which session held the lock, in which mode, about once a second (SQL Server DMVs);
- the errors from the site's log;
- screenshots.

The verdict counts as reproduced only when a save failed with the -333 message **and** the DMVs saw a session holding the read lock (S) with saves waiting behind it.

Set `KEEP=1` to leave the containers running. The accounts (`demo-look-kit-write-lock-editor-a@…`, `…-editor-b@…`) and the password (`DEMO_ONLY_Password_1!`) are fixed in `run.sh` and are **for this local demonstration only. Never reuse them, or this pattern, anywhere else.** The three containers share an internal Docker network and need no internet access at run time.

**Folder size and hardware.** The failure needs the reload to hold the read lock for more than 5 seconds.
- **On an Apple-silicon Mac**, where SQL Server's x86 image runs under Rosetta emulation, 3,000 pages with 32 properties is enough.
- **On native, faster hardware**, each query costs less, so use a bigger folder (`SEED_PAGES`). The hold is about 3 queries per page, so the threshold scales with the database's round-trip time.

## Expected result

- `./run.sh`: **REPRODUCED**.
  - Most of B's saves return HTTP 200. One or more, made while the reload runs, return HTTP 500 after about 5 s, and the log has "Failed to acquire write lock for id: -333."
  - The DMVs show A's session holding **S** on -333, mostly `sleeping` between queries, with B's session waiting for X.
  - After the sort, B's save returns HTTP 200.
- `./run.sh control`: **CONTROL OK**. Editor B's save returns HTTP 200.

## The fix, in short

The reload only fills an in-memory cache, so it doesn't need one transaction across the whole branch. Loading the branch in bulk, as the URL-segment reload next to it already does, shortened the hold by about 8.5 times in our tests, and gave an identical cache. Loading the branch in pages, each in its own short transaction, would bound the hold whatever the folder's size.

---

*Written with Claude (Anthropic).*
