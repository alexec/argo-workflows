# A terminated Pending workflow can block a mutex until the workflow is deleted

## Component

- `workflow/sync`, `MutexStatus.LockWaiting`: `pkg/apis/workflow/v1alpha1/workflow_types.go:4467-4470`
- `Manager.ReleaseAll`: `workflow/sync/sync_manager.go:822-832`
- Call site: `releaseLocksForPendingShuttingdownWfs`, `workflow/controller/operator.go:627-638`
- Front-of-queue check: `workflow/sync/semaphore.go:244-253` (in-memory) and `workflow/sync/database_semaphore.go:315-339` (database)

## Property that fails

`NoStaleQueueEntry`: a workflow that is complete is not in the queue of a lock.
Liveness `EventuallyRuns`: a Pending workflow that waits for a free mutex gets the mutex.

## Counterexample

Three workflows use one workflow-level mutex `M`. All have the same priority. They were created in the order one, two, three.

1. `one` calls `TryAcquire` and gets `M` (`semaphore.go:181`).
2. `two` calls `TryAcquire`. `M` has a holder, so `two` is added to the queue (`semaphore.go:167`). `MutexStatus.LockWaiting` records `Waiting{M}` because `currentHolders` is not empty.
3. `one` completes. `persistUpdates` calls `ReleaseAll` (`operator.go:861`). `M` has no holder. `notifyWaiters` puts `two` in the work queue.
4. `three` is created and reconciled before `two`. `prepAcquire` adds `three` to the queue of `M` (`sync_manager.go:622`). `checkAcquire` finds `two` at the front, so `three` cannot get the lock (`semaphore.go:252`). `tryAcquireImpl` calls `LockWaiting` with `currentHolders = []` (`sync_manager.go:695-699`). `MutexStatus.LockWaiting` returns at once when there is no holder (`workflow_types.go:4468-4470`). The status of `three` has no `Waiting` entry for `M`.
5. A user terminates `three` (`argo terminate`). The next reconcile calls `TryAcquire` again (not acquired), then `releaseLocksForPendingShuttingdownWfs` calls `ReleaseAll` (`operator.go:629`). `ReleaseAll` removes queue keys only for locks in `Mutex.Waiting` (`sync_manager.go:823-832`). That list is empty, so the key `ns/three` stays in the queue of `M`. `three` is marked Failed.
6. `two` gets `M`, runs and completes. `ReleaseAll` releases `M`.
7. `four` is created and calls `TryAcquire`. The front of the queue is `ns/three` (created before `four`). `checkAcquire` returns "not acquirable" and puts `ns/three` in the work queue (`semaphore.go:249`).
8. The reconcile of `three` returns at once because the workflow has the completed label (`operator.go:303`). Nothing removes `ns/three` from the queue.
9. Step 7 repeats on each reconcile of `four`. `M` has no holder, but `four` and every later workflow wait.

`CheckWorkflowExistence` (`sync_manager.go:121`) removes the key only when the workflow `three` is deleted. With no TTL strategy and no workflow GC, `M` stays blocked.

The same flaw applies to a database mutex: the pending row of `three` stays in the state table, and it blocks the mutex for all controllers.

## Impact

A mutex is blocked for all later workflows while it has no holder. The waiting message is `Waiting for default/Mutex/my-mutex lock. Lock status: 1/1` (1 slot free of 1), so the lock looks free and the cause is not clear to an operator. The block stays until the terminated workflow is deleted.

## Why the tests do not find it

`TestMutexWfLevel` (`sync_manager_test.go:991`) makes each waiter call `TryAcquire` while the lock has a holder, so `LockWaiting` always records the wait. No test terminates a waiter that first waited while the mutex had no holder. The semaphore status (`SemaphoreStatus.LockWaiting`, `workflow_types.go:4348`) records the wait with no holder, so semaphore tests pass.

## How to reproduce

- Spec: `~/argo-fv/sync/SyncLock.tla`
- Config: `~/argo-fv/sync/Mutex.cfg` (invariant `NoStaleQueueEntry`), `~/argo-fv/sync/MutexLive.cfg` (property `EventuallyRuns`)
- Command: `~/argo-fv/sync/run.sh SyncLock.tla Mutex.cfg`
- Result: `Mutex.cfg` fails `NoStaleQueueEntry` in 8 states (1,265 states generated, 505 distinct, less than 1 s). `MutexLive.cfg` (four workflows) fails `EventuallyRuns` in 12 states and then stutters: queue `{a, b}`, no holder, `b` done (55,397 states generated, 12,901 distinct, 7 s).
- With `MUTEX_WAITING_NEEDS_HOLDER = FALSE` the checks pass: `MutexFixed.cfg` (6,953 states, less than 1 s) and `MutexLiveFixed.cfg` (37,445 states, 5 s).
- TLC 1 worker, in the `eclipse-temurin:21-jre` container. `~/argo-fv/sync/check.sh` runs all configs.
- Go test: `~/argo-fv/sync/gotest/zz_fv_confirm_test.go`, `TestFVTerminatedPendingWorkflowBlocksMutex`. Run: `go test -overlay ~/argo-fv/sync/gotest/overlay.json -run TestFVTerminatedPendingWorkflowBlocksMutex ./workflow/sync/`. The overlay adds the test file without a change to the repository.
- Test output on `main` (2f3bc673f): the status of `three` is `MutexStatus{Holding:[], Waiting:[]}`; after `two` releases, `getCurrentPending` is `[default/three]`; `four` gets `acquired=false` on 3 attempts. The test fails at the assertion that `four` gets the mutex.

## Confidence

Confirmed by test (in-memory mutex). Database mutex: confirmed by reading (`database_semaphore.go:315-339` has the same front-of-queue check, and `ReleaseAll` uses the same `Mutex.Waiting` list).
