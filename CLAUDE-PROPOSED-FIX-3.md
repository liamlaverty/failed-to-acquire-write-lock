# Proposed fix 3: make `Scope.Dispose` fail safe when a scope is disposed out of order

*Part of the investigation of [umbraco/Umbraco-CMS#14195](https://github.com/umbraco/Umbraco-CMS/issues/14195). See [CLAUDE-REPORT.md](CLAUDE-REPORT.md), section 3.2 (route 2).*

## Issue under consideration

When a scope is disposed while it isn't the ambient scope, `Scope.Dispose` throws "being disposed is not the Ambient Scope". It throws **before** it does two things:
- release the scope's locks;
- for the outermost scope, end the transaction and dispose the database connection.

The transaction is therefore never committed or rolled back. Its SQL session is left `sleeping` with an open transaction, still holding the content write lock (X on `umbracoLock` -333).

Every later save on every server then fails with `Failed to acquire write lock for id: -333`. That lasts until the connection is reclaimed (from about 40 s to over 2 minutes in our tests) or someone runs `KILL`. Saves that join the abandoned transaction in the meantime appear to succeed, but are lost.

The common trigger is extension code: a handler for a **cancellable "-ing" notification** (`ContentSaving`, `ContentPublishing`, …) that starts work which creates scopes, without suppressing execution-context flow. The background work then shares the save's ambient scope stack, and the scopes are disposed out of order.

## Rationale

- **Disposal is the last chance to release a lock.** An error path that leaves a held lock and an open transaction turns one failed operation into a site-wide outage. It also produces the issue's most-reported symptom: "a sleeping session blocks everything, and `KILL` fixes it at once".
- **The extension is at fault**, but core can contain the damage. The operation that hit the error should still fail, and everything else should keep working.

## Proposed change

In `Scope.Dispose`:
- `src/Umbraco.Infrastructure/Scoping/Scope.cs:431` on `v17/dev`, which throws at `:454`, before `ClearLocks` at `:458` and `DisposeLastScope()` at `:485`;
- on 17.8.3: throws at `:447`, `ClearLocks` at `:451`, `DisposeLastScope()` at `:478`.

When the scope finds it is not the ambient scope:
1. release this scope's locks;
2. if it is the outermost scope, **abort** its transaction and dispose its database connection;
3. then throw the same exception as today.

## Demonstrated in scenario

[Scenario 2: abandoned transaction](scenario-2-abandoned-transaction/).

## Measured effect

- **Before** (an isolated test, 10/10): the session was left `sleeping` and holding -333. Every later save of an unrelated document failed after 5.0 s, until `KILL`.
- **Through the real Management API save**, with such a handler installed: 17 of 20 saves leaked the transaction. The scheduled-publishing job with the same handler leaked it in 6 of 10 runs, and then stalled all distributed jobs.
- **With the fail-safe disposal** (a scratch version): 0 of 5 leaks, and the next save took 5–8 ms.

## Bug fix or design change?

**Bug fix** (defensive). It changes only an error path.

## Trade-offs and risks

- **The failing operation's writes are rolled back instead of left pending.** They would be lost anyway when the abandoned session died, so this makes the outcome explicit and immediate.
- **Disposal code is sensitive.** The change must not double-dispose, and must leave the ambient stack consistent for the caller that catches the exception. It needs careful tests around nested and concurrent scopes.

## Workaround available today

- **Extension authors:** wrap background work in `ExecutionContext.SuppressFlow()`, or move it to the "-ed" handler (`ContentSaved`, `ContentPublished`), which runs after the commit. Both gave 0 leaks.
- **Operators:** find the `sleeping` session holding -333 (`sys.dm_tran_locks` joined with `sys.dm_exec_sessions`) and `KILL` it. The scenario's `run.sh` contains a ready-made query.

## Compatibility

No public API change. Only the behaviour after an existing exception changes. This is safe within a major version.

## Related upstream work

`89bfe9dda37` ([#23492](https://github.com/umbraco/Umbraco-CMS/pull/23492)), "Scoping: Isolate the ambient scope stacks across execution context flows", fixed the case where the parent's ambient scope stack was empty. The non-empty case, which is a child flow sharing a parent's stack, still disposes out of order.

## Confidence and open questions

- The fail-safe version was measured on a small sample (5 runs). It needs a fuller test suite before it ships.
- No trigger was found in core code alone. Which published packages use the risky pattern hasn't been surveyed.
- Request-end clean-up (`HttpScopeReference`) saw no ambient scope in any leaking request, so it doesn't rescue these cases today.

## How to verify

- **Browser:** `./run.sh` in `scenario-2-abandoned-transaction` against a build with the fix. Editor A's save still fails, but no session is left holding -333, and editor B's save succeeds without a `KILL`.
- **Integration test:** dispose an outer scope while a child flow's scope is still ambient. Assert that the exception is thrown, and that no open transaction and no lock remain afterwards.

---

*Written with Claude (Anthropic).*
