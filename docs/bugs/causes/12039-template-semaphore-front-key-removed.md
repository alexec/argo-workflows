# A template-level semaphore stops giving locks to waiting workflows while it has free slots

- Issue: https://github.com/argoproj/argo-workflows/issues/12039
- Still possible on main: no (fixed by `a0f0b37a5`, #16613, 2026-08-12; main at f0cea270d)

## Property

Every key in the queue of a lock is a node that waits for the lock, and every waiting node is in the queue (`NoStaleQueueEntry`, `NoLostWaiter` in `hack/fv/tla/sync/TemplateLock.tla`).

## Cause

All nodes of one workflow that use a template-level lock have keys `ns/workflow/nodeID` in one queue. `checkAcquire` lets a key pass the front of the queue when it has the same workflow name as the front key (`isSameWorkflowNodeKeys`, `workflow/sync/semaphore.go:205`, used at `:246`). Thus a second node of a workflow can take the lock while the first node of the same workflow is at the front.

Before #16613, `tryAcquire` then removed the front key from the queue (`s.pending.pop()`, `semaphore.go:275` in v3.4.7 and until 2026-08-12), not the key of the node that acquired. Two things follow:

1. The node that holds the lock stays in the queue and becomes a stale front key. All other workflows see "isn't at the front" while the semaphore has free slots. The key leaves the queue only when this node releases the lock (10 minutes in the issue).
2. The node that waits is no longer in the queue. `notifyWaiters` (`semaphore.go:137`) enqueues only the workflows of queue entries, so a release does not notify this workflow.

With 700 workflows that have 4 parallel steps each, this happens often. The queue fills with stale keys of holders, and the number of running pods falls below the limit. A restart of the controller empties the queue and the pods start again. This matches the observations in the issue (the lock is free, the workflows enqueue, and none acquires; a restart helps). The database semaphore keeps its queue in a table and removes the key of the holder (`database_semaphore.go`), but comments of 2026 report the same symptom with a database semaphore on 4.0.2. I did not find the cause of that case (see Confidence).

The comment about write amplification (`SemaphoreStatus.LockWaiting` always returns true) is already fixed on main: `LockWaiting` now compares the holders with `sameHolders` (`pkg/apis/workflow/v1alpha1/workflow_types.go:4358`). The waiting message still changes with the free-slot counter, and the node message follows it.

## Trace

Config `TemplateFront.cfg` (the Go behavior of v3.4.7), invariant `NoStaleQueueEntry`, 5 states.

| Step | Model action | Go code |
|---|---|---|
| 1 | `TryAcquire(w1.a)`: takes the lock | `operator_template_execution.go:141` -> `sync_manager.go:477` -> `semaphore.go:264` |
| 2 | `TryAcquire(w2.a)`: waits, is the only key in the queue | `sync_manager.go:595` (`addToQueue`), `semaphore.go:246` |
| 3 | `Complete(w1.a)`: releases the lock | `operator.go:2611` -> `sync_manager.go:727` |
| 4 | `TryAcquire(w2.b)`: same workflow name as the front `w2.a`, so it takes the lock | `semaphore.go:205`, `:246` |
| 5 | The queue holds `w2.b` (holder) and not `w2.a` (waiting) | `semaphore.go:275` (`pending.pop()`) |

## Go test

`TestFVTemplateSameWorkflowAcquireRemovesOwnKey` in `workflow/sync/fv_template_test.go`. Command: `go test -tags fv -run TestFVTemplateSameWorkflowAcquireRemovesOwnKey ./workflow/sync/`.

On main it passes, because #16613 is in main. With `semaphore.go:275` changed back to `s.pending.remove(s.pending.peek().key)` (the code before #16613), it fails:

```text
Error:      Not equal:
            expected: []string{"default/w2/a"}
            actual  : []string{"default/w2/b"}
Messages:   the queue must hold the waiting node only: the key of the node that holds the lock is stale
```

## Proposed fix

None needed: `a0f0b37a5` changes `s.pending.pop()` to `s.pending.remove(holderKey)`.

## Evidence for the fix

- Model: `TemplateFrontFixed.cfg` passes (903 states generated, 205 distinct). `TemplateFront.cfg` still fails (the Go behavior before #16613).
- Go test: passes on main, fails with the old line.
- `make fv-check`: all configs give their expected result.

## Confidence

medium. The cause is certain for in-memory semaphores and mutexes in v3.4.7: the model, the code and the test agree, and the maintainer who fixed it (#16567) describes the same dropped notification. It matches the symptoms of the issue. I could not run 700 workflows, so I did not reproduce the exact throughput numbers. The model does not have the workqueue, so it does not show the missed notification directly. It shows the two states that cause it. Reports of the same symptom with a database semaphore (4.0.2, before #16613) have another cause or a cause that I did not find: the database queue has only waiting rows, and the front check uses `queue[0]` of live controllers (`database_semaphore.go:300-330`). A second cause of a stale front key is in `17865-ended-workflow-leaves-key-in-second-lock-queue.md`.
