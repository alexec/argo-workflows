# TLA+ models of workflow/sync

Models of the synchronization locks in `workflow/sync` (argo-workflows `main`, 2f3bc673f) and their call sites in `workflow/controller`. Each Manager method runs under `sm.lock`, so each method is one step. One reconcile of one workflow is one step.

Run all models: `make fv-check`. Run one: `make fv-tlc SPEC=hack/fv/tla/sync/SyncLock.tla CFG=hack/fv/tla/sync/Mutex.cfg`. Configs named `*Fixed*` change one constant to the behaviour that is correct, and must pass. The first lines of each config give its spec and its expected result.

## Models

| Spec | What it models |
|---|---|
| `SyncLock.tla` | One workflow-level lock (in-memory mutex or semaphore): `TryAcquire` (prepAcquire, checkAcquire, front-of-queue check, `LockWaiting`), `ReleaseAll` on completion, terminate of a Pending workflow, delete, `CheckWorkflowExistence`, controller restart (`Initialize` from Running workflows). |
| `MixedTx.tla` | One synchronization with an in-memory mutex and a database mutex. `TryAcquire` in a transaction that commits or aborts; `ReleaseAll`. |
| `Weighted.tla` | `prioritySemaphore` bookkeeping: `lockHolder`, the `x/sync` Weighted semaphore, the cached limit and `resize`, `acquire`, `reacquire`, `release`, with limit changes at any time. |

## Results

| Spec / config | Property | Result |
|---|---|---|
| SyncLock / Mutex | TypeOK, LimitRespected, NoStaleHolder, NoStaleQueueEntry | **NoStaleQueueEntry fails** (8 states) |
| SyncLock / MutexFixed | same | pass (6,953 states) |
| SyncLock / MutexLive (4 workflows) | EventuallyRuns | **fails** (12 states, then stutter) |
| SyncLock / MutexLiveFixed | EventuallyRuns | pass (37,445 states) |
| SyncLock / NsCollision | TypeOK, LimitRespected, NoQueueJump | **NoQueueJump fails** (8 states) |
| SyncLock / NsCollisionFixed | same | pass (3,484 states) |
| SyncLock / Semaphore (limit 2, restart on) | TypeOK, LimitRespected, NoStaleHolder, NoStaleQueueEntry, NoQueueJump | pass (3,965 states) |
| Weighted / Weighted (4 keys, limit 0..3) | WeightedConsistent, SizeIsLimit, NoAcquireOverLimit | pass (2,292 states) |
| MixedTx / MixedTx | NoStaleHolder | **fails** (3 states) |
| MixedTx / MixedTxFixed | NoStaleHolder, MemMatchesStatus | pass (83 states) |

Properties that pass with the Go behaviour:

- Holders never exceed the limit, for a mutex and for a semaphore, with controller restarts (`LimitRespected`).
- A completed workflow never keeps an in-memory hold through the status-driven `ReleaseAll` when all transactions commit (`NoStaleHolder`).
- The semaphore status records every wait, so semaphore queues have no stale entry (`Semaphore.cfg`).
- The Weighted semaphore always equals min(holders, limit) through resizes up and down, `reacquire` above the limit, and `release` (no `Release` panic, no acquire over the limit).

## Bugs (confirmed by Go test; files in `docs/bugs/`)

1. `terminated-pending-workflow-blocks-mutex-queue.md`: `MutexStatus.LockWaiting` records no wait when the mutex has no holder, so `ReleaseAll` on terminate leaves the queue key, and the mutex is blocked until the workflow is deleted.
2. `aborted-db-transaction-leaks-in-memory-lock.md`: an aborted transaction does not undo the in-memory acquisition, and the status does not record it, so `ReleaseAll` cannot release it.
3. `same-name-workflow-in-other-namespace-jumps-lock-queue.md`: `isSameWorkflowNodeKeys` compares only the workflow name, so a same-named workflow in a different namespace passes the front of a shared lock's queue.

## Go tests

The tests are `workflow/sync/fv_bugs_test.go` and `workflow/sync/fv_db_bugs_test.go`, with the build tag `fv`: `go test -tags fv -run TestFV ./workflow/sync/`. Each test fails while its bug is not fixed. The database test needs Docker (on Colima: `DOCKER_HOST=unix://$HOME/.colima/default/docker.sock TESTCONTAINERS_RYUK_DISABLED=true`).

## Not modelled

Template-level locks with more than one lock per template (`node.SynchronizationStatus.Waiting` records only the first lock that failed), several controllers on one database lock, the advisory lock table (`lock()`/`unlock()`), and priority changes after a wait starts. Candidates seen while reading, not checked: `databaseSemaphore.unlock` deletes the lock-table row by name only (`util/sync/db/queries.go:342`), so it can delete another controller's row (the SERIALIZABLE transaction still guards the state table); `Initialize` lists only Running workflows (`controller.go:648`), but a workflow can save a hold while Pending (`operator.go:403-405`, a suspended workflow that was waiting). A later `TryAcquire` makes it wait again, so I found no double hold.
