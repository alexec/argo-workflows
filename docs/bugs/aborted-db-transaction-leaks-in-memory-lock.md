# An aborted database transaction keeps an in-memory lock that no status records

## Component

- `Manager.TryAcquire`, database branch: `workflow/sync/sync_manager.go:513-553`
- `tryAcquireImpl`: `workflow/sync/sync_manager.go:667-690`
- In-memory acquire: `workflow/sync/semaphore.go:179-185`, `:273-276`
- `Manager.ReleaseAll`: `workflow/sync/sync_manager.go:765-851`

## Property that fails

`NoStaleHolder`: only a workflow that is not complete holds a lock.
`MemMatchesStatus`: the in-memory holder of a lock is recorded in the workflow status, which `ReleaseAll` reads.

## Counterexample

Workflow `a` has a workflow-level synchronization with an in-memory mutex and a database mutex of the same name. The docs recommend this to migrate from one to the other (see `sync_manager_dual_lock_test.go:37-43`).

1. `a` reconciles. `TryAcquire` sees a database lock, so it runs `tryAcquireImpl` in a SERIALIZABLE transaction (`sync_manager.go:533`).
2. All `checkAcquire` calls pass. `tryAcquire` on the in-memory mutex adds `ns/a` to `lockHolder` and removes it from the queue (`semaphore.go:181`, `:275`). This change is in memory, not in the transaction.
3. `tryAcquire` on the database mutex, or the commit, fails with a serialization conflict.
4. The transaction rolls back. `TryAcquire` restores `wf.Status.Synchronization` from the snapshot (`sync_manager.go:539`). The in-memory `lockHolder` still has `ns/a`.
5. Steps 2-4 repeat for each of the 5 retries (`dbRetryBackoff`, `:568`). Each retry sees "already held" for the in-memory mutex. All attempts fail, and `TryAcquire` returns the error. The operator requeues `a` (`operator.go:314-326`). `a` stays Pending. Its status has no `Holding` entry for the in-memory mutex.
6. Before a later attempt succeeds, workflow `c` gets the database mutex. `a` is then terminated: its next `TryAcquire` returns "not acquired" and `releaseLocksForPendingShuttingdownWfs` calls `ReleaseAll` (`operator.go:629`). A non-retryable database error has the same result through `markWorkflowFailed` (`operator.go:336`) and `persistUpdates` (`operator.go:861`).
7. `ReleaseAll` releases only the locks in `Status.Synchronization.Mutex.Holding` (`sync_manager.go:808-820`). The in-memory mutex is not there, so `ns/a` stays in `lockHolder`.
8. Workflow `b` uses only the in-memory mutex. `checkAcquire` finds no free slot. `b` waits.

`CheckWorkflowExistence` frees the mutex only when `a` is deleted.

## Impact

An in-memory mutex or semaphore slot stays held by a workflow that is complete. All other workflows that use the lock wait until that workflow is deleted. The status of `a` does not show the hold, so `kubectl get wf -o yaml` does not show the cause.

## Why the tests do not find it

`TestTryAcquireSurfacesSerializationConflict` (`sync_manager_conflict_test.go:94`) replaces both locks with stubs. It checks that the status has no `Holding` entry after the abort, but it has no real in-memory lock, so it cannot see the in-memory holder that stays.

## How to reproduce

- Spec: `hack/fv/tla/sync/MixedTx.tla`
- Config: `hack/fv/tla/sync/MixedTx.cfg` (invariant `NoStaleHolder`)
- Command: `make fv-tlc SPEC=hack/fv/tla/sync/MixedTx.tla CFG=hack/fv/tla/sync/MixedTx.cfg`
- Result: `NoStaleHolder` fails in 3 states: `AttemptAbort("a")`, then `End("a")` (18 states generated, 12 distinct, less than 1 s).
- With `ROLLBACK_MEMORY = TRUE` (`MixedTxFixed.cfg`) `NoStaleHolder` and `MemMatchesStatus` pass (83 states, less than 1 s).
- Go test (needs Docker for the Postgres test container): `workflow/sync/fv_db_bugs_test.go`, `TestFVAbortedTxLeaksInMemoryMutex` (build tag `fv`). Run with `DOCKER_HOST` set to the Docker socket (on Colima: `unix://$HOME/.colima/default/docker.sock`) and `TESTCONTAINERS_RYUK_DISABLED=true`: `go test -tags fv -run TestFVAbortedTxLeaksInMemoryMutex ./workflow/sync/`. The test uses a real Postgres transaction and a real in-memory mutex. It replaces only the database mutex with the `stubLock` of `sync_manager_conflict_test.go`, which returns a serialization conflict.
- Test output on `main` (2f3bc673f): after the failed `TryAcquire`, in-memory holders are `[default/wf-a]` and the status is `MutexStatus{Holding:[], Waiting:[]}`. After `ReleaseAll(wf-a)` the holders are still `[default/wf-a]`. `wf-b` gets `acquired=false`, `Lock status: 0/1`. The test fails at the assertion that `wf-b` gets the mutex.

## Confidence

Confirmed by test (Postgres). The way the operator reaches `ReleaseAll` after the abort (step 6) is confirmed by reading `operator.go:310-352`.
