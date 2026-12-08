# A worker container that restarts ends the pooled node while main still runs its task

## Component

Workflow controller and executor, hot worker pools (pooled tasks).

- `workflow/controller/pooled_liveness.go:150`: `claimantGone` says that the claim has ended when the worker container restarted after the claim (`restartCount` is higher than the count in the ledger) and is not running.
- `workflow/controller/pooled_liveness.go:79`: `checkClaimedTask` then calls `endDeadClaim`.
- `workflow/controller/pooled_liveness.go:297` and `:319`: `endDeadClaim` ends the node as Error and marks its task result complete. The node is finished, so its retry, its dependents and its exit handler start.
- `workflow/controller/pool_deployment.go:99`: pool pods have `restartPolicy: Always`. The worker container restarts alone. The main container (`emissary --loop`) does not restart.
- `workflow/executor/poolpod/protocol.go:157` (`WaitNext`) and `:372` (`Take`): main starts the task that `current` names. It does not check that the worker is alive.
- `workflow/executor/pool.go:475` (`settleCurrent`): only the next worker run stops main's task. This happens only after the worker gets to `RecoverPool` (`cmd/argoexec/executor/worker.go:113`). In CrashLoopBackOff, that can take minutes, or never happen.

## Property that fails

- `FinishedNodeNotRunning`: a node that the persisted status shows as finished has no task that runs.
- `AtMostOneRunning`: no two attempts of a step run at the same time.

## Counterexample

TLC config `WorkerCrashLoopDoubleRun.cfg` (18 states, two pool pods):

1. The controller enqueues node 1 on TaskSet T (`pooled_dispatch.go:97`).
2. Worker p1 claims T: it creates the result (`protocol.go:387`).
3. The controller records the claim with p1's worker restart count, 0 (`pooled_ingest.go:85`, `pooled_claim.go:86`).
4. Worker p1 reads T (`protocol.go:401`) and offers the task to main (`Pool.Offer`).
5. Worker p1 dies, for example from an OOM kill or a failed API call at start-up. The kubelet puts it in CrashLoopBackOff. Its restart count is now 1, and it does not run.
6. The controller sees `restartCount 1 > 0` and a worker that does not run (`pooled_liveness.go:150`). `endDeadClaim` reads the claim live, finds it incomplete, and ends node 1 as Error with its task result synced (`:297`, `:319`).
7. The retry strategy creates node 2. The controller enqueues it on a new TaskSet in the same reconcile.
8. Main in pod p1 takes node 1's task (`protocol.go:372`) and runs it. The worker offered it before it died.
9. Worker p2 claims node 2's task, offers it, and main in pod p2 runs it.
10. Two attempts of the same step run at the same time. Node 1 is finished, but its task runs.

`WorkerCrashLoop.cfg` gives the shorter trace (13 states) to `FinishedNodeNotRunning`. The same occurs if main had already started the task before the worker died (steps 4 and 8 change order).

## Impact

- A step runs twice at the same time: the failed attempt in the old pod's main and the retry. A step that is not idempotent (writes to a database, sends a message) does its work two times.
- If the step has no retry, the node shows Error, but its command runs to the end. The workflow can complete, and the output of the command is lost.
- A pod's node does not have this problem. A pod's main container stops when its pod is deleted, and the node does not end while main runs.
- The claim's restart rule (`pooled_liveness.go:120` to `:135`) says that a crash-looping worker means that the claim has ended. That is true for the claim, but not for main's process.

## Why existing tests miss it

- `pooled_liveness` tests (`claimantGone`) check the controller's decision against a pod status only. They do not model main.
- The executor tests of `RecoverPool` and `settleCurrent` start a new worker run. They do not test the time while the worker is down.
- No test has the controller and the main container of the same pod in one scenario.

## How to reproduce

- Spec: `hack/fv/tla/dispatch/PooledDispatch.tla`
- Configs: `hack/fv/tla/dispatch/WorkerCrashLoopDoubleRun.cfg` and `hack/fv/tla/dispatch/WorkerCrashLoop.cfg` (WorkerCrash = TRUE, Retry = TRUE, two pods).
- Command: `make fv-tlc SPEC=hack/fv/tla/dispatch/PooledDispatch.tla CFG=hack/fv/tla/dispatch/WorkerCrashLoopDoubleRun.cfg`, and the same with `WorkerCrashLoop.cfg`. The results below are from TLC 2.x with `-workers 1`; `make fv-check` runs both configs.
- Result: `AtMostOneRunning` violated after 22,037 states generated (6,880 distinct), in 3 s. `FinishedNodeNotRunning` violated after 3,347 states generated (1,310 distinct), in 1 s.
- Control: `Baseline.cfg` and `LostWriteAdopt.cfg` (no worker crash) pass.

## Confidence

Confirmed by reading. I checked each step of the trace against the Go lines above. This includes that main has no watchdog on the worker (`workflow/executor/poolpod/doc.go`). I did not run it as a Go test or in a cluster.
