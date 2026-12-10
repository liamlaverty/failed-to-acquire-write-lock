# Proposed fix 8: name the lock holder when a lock times out

*Part of the investigation of [umbraco/Umbraco-CMS#14195](https://github.com/umbraco/Umbraco-CMS/issues/14195). See [CLAUDE-REPORT.md](CLAUDE-REPORT.md), section 3.5.*

## Issue under consideration

`Failed to acquire write lock for id: -333` describes the **waiter**: the save that gave up after 5 seconds. It says nothing about the **holder**, the operation that kept the lock.

Locks are also taken lazily, at the first database access in a scope. So the stack trace points at whatever happened to touch the database first inside the failing save, not at the cause. The holder may also be on another server, or be a background job.

Everyone who reports the issue therefore starts from the wrong end. Finding the holder today needs SQL Server's dynamic management views (DMVs) at the moment of the failure. Every scenario in this repository needed them to name the cause.

## Rationale

- **Most of the causes found in this investigation are legitimate operations that take too long.** Publishing a large branch, reloading a cache, saving a document type and a start-up rebuild are all examples. Naming the holder in the log would let site owners find and schedule them, without a database administrator.
- **It costs nothing on the success path.** The extra work runs only after a timeout.

## Proposed change

When a distributed lock times out (`DistributedWriteLockTimeoutException` or `DistributedReadLockTimeoutException`):
1. **In-process holders:** log which scopes in this process hold or are waiting on that lock id, with a short description of each scope's operation and its age. This needs a lightweight registry of lock acquisitions per scope.
2. **On SQL Server**, best effort: query the blocking session for the lock row (`sys.dm_exec_requests.blocking_session_id`, `sys.dm_exec_sessions`, `sys.dm_tran_active_transactions`, `sys.dm_exec_input_buffer`). Log its host name, status, transaction age and last statement. If the database user lacks the permission, skip this step quietly.

**Also worth revisiting:** the 60 s read and 5 s write timeouts. Our measurements show that raising the write timeout doesn't solve the problem. With 20 s or 60 s, saves stopped failing but waited 9–13 s, and back-office reads stalled for longer (8–11 s). A logged holder is more useful than a different number.

## Demonstrated in scenario

All five scenarios. Each `run.sh` samples the DMVs and puts the holder in its report: host, session, lock mode, transaction age and last statement. That is the information this fix would log.

## Measured effect

Not applicable: this changes diagnostics, not behaviour.

## Bug fix or design change?

**A diagnostics improvement**, neither a bug fix nor a change of behaviour.

## Trade-offs and risks

- **Permissions:** the DMV queries need `VIEW SERVER STATE` (SQL Server), or `VIEW DATABASE STATE` (Azure SQL Database). Many sites don't grant these. Step 2 must degrade gracefully.
- **Cost on the failure path:** one extra query per timeout. On a site failing many saves at once, that should be rate-limited.
- **Information in logs:** the last statement of another session can contain data. Log the statement text without parameter values.

## Workaround available today

Run the DMV query yourself while the failures happen. Each scenario's `run.sh` contains one, as the `LOCKS` variable. Look for a session holding a lock on the `umbracoLock` -333 row, and note its host, status, transaction age and last statement.

## Compatibility

Logging only. This is safe within a major version.

## Related upstream work

None known.

## Confidence and open questions

- The design hasn't been prototyped.
- The in-process registry needs care to avoid adding cost to every scope.

## How to verify

Run any scenario against a build with the fix. The site log's entry for the -333 failure should name the holder: for example, "held by site1, session 75, transaction age 7.5 s, last statement SELECT … umbracoPropertyData …". It should match the DMV sample in the scenario's report.

---

*Written with Claude (Anthropic).*
