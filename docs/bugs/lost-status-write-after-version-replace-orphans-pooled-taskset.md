# A lost status write after a version replacement leaves an orphan pooled TaskSet that workers run

## Component

Workflow controller, hot worker pools (pooled tasks).

- `workflow/controller/pooled_dispatch.go:41`: `executePooled` calls `replaceOtherVersionTask`.
- `workflow/controller/pooled_dispatch.go:168`: `Drop` deletes the old TaskSet (UID T1).
- `workflow/controller/pooled_dispatch.go:179`: the ledger is set to nil, in memory only.
- `workflow/controller/pooled_dispatch.go:97`: `Enqueue` creates a new TaskSet (UID T2) in the same reconcile.
- `workflow/controller/operator.go:872`: `persistUpdates` writes the status. If the write fails with an error that is not a conflict (line 881), or the controller stops before this line, the ledger with T2 is lost.
- `workflow/controller/pooled_ingest.go:41`: a claim with TaskSet UID T2 does not match the ledger (T1), so the controller deletes it (`Discard`).
- `workflow/controller/pooled_liveness.go:170` and `:312`: TaskSet T1 is not in the cache, so `checkTaskSetLost` ends the node as Error, with the task result synced.
- `workflow/controller/pooled_ack.go:98`: `Ack` uses UID T1 as precondition. It gets `ErrStale` and leaves T2.

## Property that fails

- `FinishedNodeNotRunning`: a node that the persisted status shows as finished has no task that runs.
- `RunningClaimHeld`: the controller does not delete the claim of a task that main runs.

## Counterexample

TLC config `ReplaceLostWriteEnded.cfg` (14 states):

1. The node is enqueued on TaskSet T1, which an earlier controller version created. Nothing has claimed it.
2. A new controller version starts a reconcile.
3. `replaceOtherVersionTask` calls `Drop`. `Drop` deletes T1 (`pooled_dispatch.go:168`, `protocol.go:198`).
4. `Drop` reads the result live and finds none (`protocol.go:201`). The ledger is set to nil (`pooled_dispatch.go:179`).
5. `Enqueue` creates T2 (`pooled_dispatch.go:97`). The in-memory ledger records T2 (`:115`).
6. The status write is lost (`operator.go:872` to `:881`). The persisted ledger still records T1.
7. The next reconcile starts from the persisted status (ledger T1).
8. `checkEnqueuedTask` finds no claim on T1 and no T1 in the cache. `checkTaskSetLost` ends the node as Error and marks its task result complete (`pooled_liveness.go:170`, `:312`, `:319`). The grace period counts from the old `enqueuedAt`, so it has already passed.
9. The status write succeeds. The node is finished. `Ack` deletes nothing, because T2 has a different UID (`pooled_ack.go:98`).
10. A worker gets T2 as a candidate. T2 has no result.
11. The worker creates the claim (`protocol.go:387`) and reads T2 (`protocol.go:401`). T2 exists, so the claim stands.
12. The worker offers the task to main. Main runs the command of a node that has already finished.

Config `ReplaceLostWrite.cfg` (13 states) shows a second outcome of the same lost write. The controller deletes the claim on T2 (`pooled_ingest.go:41` to `discardPooledResult`) between the worker's create (step 11) and its TaskSet read. `Claim` reads only the TaskSet, not its own result, so the worker runs the task with no claim. The claim watch starts after `Claim` returns (`watch.go:279`). If the result's add and delete events came before the watch started, the watch does not see the loss. While the task runs with no claim, T2 has no result, so another worker can claim T2 and run the same task at the same time.

## Impact

- A node shows Error ("WorkflowTaskSet ... deleted") while its task runs, or after it has run.
- T2 stays until the workflow completes (`pooledTaskSetsRemain` finds it in the cache). Until then, workers claim T2 again and again. On each claim, main starts the user's command. The controller then deletes the claim. Each run has side effects.
- A retry of the node runs at the same time as these orphan runs.
- The time window is a reconcile that replaces a task on the first reconcile after a controller upgrade. This is also when controller restarts and failed writes are most probable.

## Why existing tests miss it

- `pooled_dispatch_test.go` tests `replaceOtherVersionTask` in one reconcile, and the persist succeeds.
- The tests of a lost status write (adoption, `Enqueued.Adopted`) start from a node with no ledger. In that case `Enqueue` adopts the TaskSet. They do not start from a node whose old ledger records a TaskSet that was replaced.
- No test runs a worker claim against a ledger that records an older TaskSet UID of the same node.

## How to reproduce

- Spec: `hack/fv/tla/dispatch/PooledDispatch.tla`
- Configs: `hack/fv/tla/dispatch/ReplaceLostWriteEnded.cfg` and `hack/fv/tla/dispatch/ReplaceLostWrite.cfg` (OldVersion = TRUE, LostWrite = TRUE, one pod).
- Command: `make fv-tlc SPEC=hack/fv/tla/dispatch/PooledDispatch.tla CFG=hack/fv/tla/dispatch/ReplaceLostWriteEnded.cfg`, and the same with `ReplaceLostWrite.cfg`. The results below are from TLC 2.x with `-workers 1`; `make fv-check` runs both configs.
- Result: `FinishedNodeNotRunning` violated after 755 states generated (352 distinct), in 1 s. `RunningClaimHeld` violated after 607 states generated (295 distinct), in 1 s.
- Control: `Baseline.cfg` (the same replacement, no lost write) and `LostWriteAdopt.cfg` (a lost write, no replacement) pass.

## Confidence

Confirmed by reading. I checked each step of the trace against the Go lines above. I did not run it as a Go test.
