# A workflow that ends while a node waits for two locks leaves the key of the node in the queue of the second lock

- Issue: https://github.com/argoproj/argo-workflows/issues/17865 (found while checking #12039; no own issue)
- Still possible on main: yes (main at f0cea270d)

## Property

Every key in the queue of a lock is a node that waits for the lock (`NoStaleQueueEntry` in `hack/fv/tla/sync/TemplateLock.tla`).

## Cause

A template can list more than one lock (`synchronization.mutexes` or `semaphores`). `TryAcquire` adds the node key to the queue of every lock (`prepAcquire`, `workflow/sync/sync_manager.go:595`). When the node cannot take all locks, `tryAcquireImpl` returns only the first lock that failed (`sync_manager.go:651`, `failedLockName`), and `handleSynchronization` stores this one name in `node.SynchronizationStatus.Waiting` (`workflow/controller/operator_template_execution.go:163`).

`ReleaseAll` (end of the workflow, `operator.go:861`; terminate of a Pending workflow, `operator.go:629`) removes the node key only from the queue of the lock in `Waiting` (`sync_manager.go:837-844` before the fix). The key stays in the queues of the other locks. A key of an ended workflow at the front of a queue blocks the lock for all other workflows ("isn't at the front", `semaphore.go:246`) until the workflow is deleted (`CheckWorkflowExistence`, `sync_manager.go:121`). Workflow-level locks are not affected: `LockWaiting` records every lock.

## Trace

Config `TemplateMulti.cfg`, invariant `NoStaleQueueEntry`, 4 states.

| Step | Model action | Go code |
|---|---|---|
| 1 | `TryAcquire(w1.a)`: takes locks A and B | `sync_manager.go:477`, `semaphore.go:264` |
| 2 | `TryAcquire(w1.b)`: waits; it is in both queues; the status records A | `sync_manager.go:595`, `:651`, `operator_template_execution.go:163` |
| 3 | `Terminate(w1)`: `ReleaseAll` removes the key from the queue of A only | `operator.go:861` -> `sync_manager.go:765`, node loop |
| 4 | The queue of B holds `w1.b` of an ended workflow | invariant `NoStaleQueueEntry` fails |

## Go test

`TestFVTemplateEndedWorkflowLeavesKeyInSecondLockQueue` in `workflow/sync/fv_template_test.go`. Command: `go test -tags fv -run TestFVTemplateEndedWorkflowLeavesKeyInSecondLockQueue ./workflow/sync/`. On main (`f0cea270d`) it fails:

```text
Messages:   default/Mutex/tmpl-b: queue has the key of an ended workflow: [default/ended/n2]
waiter attempt 2: acquired=false msg="Waiting for default/Mutex/tmpl-b lock. Lock status: 1/1"
Messages:   waiter must acquire two free locks; the ended workflow's key blocks the queue front
```

## Proposed fix

Commit `6b612b16e` on branch `fv/podgc-sync`. In `ReleaseAll`, remove the key of a waiting node from the queue of every lock in the lock map (`removeFromQueue` does nothing for a key that is not in the queue):

```go
key := getHolderKey(wf, node.ID)
for _, lock := range sm.syncLockMap {
    if err := lock.removeFromQueue(ctx, key); err != nil { ... }
}
```

For a database lock, each `removeFromQueue` is one DELETE. The loop runs only for a node that waits when its workflow ends.

## Evidence for the fix

- Model: `TemplateMultiFixed.cfg` passes (903 states generated, 205 distinct). `TemplateMulti.cfg` still fails.
- Go test: passes with the fix.
- The other tests of `workflow/sync` give the same result as before the change (the tests that need Docker fail on this machine with and without the change).
- `make fv-check`: all configs give their expected result.

## Confidence

high for the defect (model, code and test agree). medium for the effect on #12039: that issue uses one semaphore, so this is a separate cause of the same symptom. The model does not have a delete of the workflow, which also cleans the queue (`CheckWorkflowExistence`).
