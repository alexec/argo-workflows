# A workflow with the same name in a different namespace can go before the front of a lock queue

## Component

- `isSameWorkflowNodeKeys`: `workflow/sync/semaphore.go:205-214`
- Callers: `prioritySemaphore.checkAcquire`, `workflow/sync/semaphore.go:244-253`; `databaseSemaphore.checkAcquire`, `workflow/sync/database_semaphore.go:326`
- Lock in another namespace: `Mutex.Namespace` and `SemaphoreRef.Namespace`, `workflow/sync/lock_name.go:51-80`

## Property that fails

`NoQueueJump`: a workflow gets a lock only when it is at the front of the queue (or the front is another node of the same workflow).

## Counterexample

Mutex `shared/Mutex/m` is used by workflows in two namespaces (`mutexes: [{name: m, namespace: shared}]`).

1. `team-a/other` gets the mutex.
2. `team-a/deploy` calls `TryAcquire`. It waits at the front of the queue.
3. `team-b/deploy` (created later) calls `TryAcquire`. It waits behind `team-a/deploy`.
4. `team-a/other` completes and releases the mutex. `notifyWaiters` puts `team-a/deploy` in the work queue.
5. `team-b/deploy` reconciles first. `checkAcquire` compares its key with the front key `team-a/deploy`. `isSameWorkflowNodeKeys` compares only element 1 of the split keys, the workflow name (`semaphore.go:213`). Both names are `deploy`, so the check says "same workflow" and `team-b/deploy` is not stopped at `semaphore.go:246`.
6. The slot is free, so `team-b/deploy` gets the mutex before `team-a/deploy`.

## Impact

Priority and creation order are not kept for locks that are shared across namespaces. A workflow in one namespace can take the place of a workflow with the same name in a different namespace. Names such as `deploy` or `nightly` are common in each team's namespace. With a database lock, the check at `database_semaphore.go:326` has the same flaw.

## Why the tests do not find it

All tests of `isSameWorkflowNodeKeys` and of the queue use one namespace (`default`).

## How to reproduce

- Spec: `hack/fv/tla/sync/SyncLock.tla`
- Config: `hack/fv/tla/sync/NsCollision.cfg` (invariant `NoQueueJump`)
- Command: `make fv-tlc SPEC=hack/fv/tla/sync/SyncLock.tla CFG=hack/fv/tla/sync/NsCollision.cfg`
- Result: `NoQueueJump` fails in 8 states (1,117 states generated, 492 distinct, less than 1 s).
- With `SAME_WF_NAME_ONLY = FALSE` (`NsCollisionFixed.cfg`) the check passes (3,484 states, less than 1 s).
- Go test: `workflow/sync/fv_bugs_test.go`, `TestFVSameNameOtherNamespaceJumpsQueue` (build tag `fv`). Run: `go test -tags fv -run TestFVSameNameOtherNamespaceJumpsQueue ./workflow/sync/`.
- Test output on `main` (2f3bc673f): `team-b/deploy: acquired=true`, then `team-a/deploy: acquired=false`, `Lock status: 0/1`. The test fails at the assertion that `team-b/deploy` must wait.

## Confidence

Confirmed by test (in-memory mutex). Database lock: confirmed by reading (`database_semaphore.go:326`).
