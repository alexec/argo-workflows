# TLA+ model of the Argo Workflows pooled-task protocol

`PooledDispatch.tla` models how the controller hands a pooled task to a hot worker pool pod, and how the pod gives it back. Each step is one API call or one file-protocol write in the Go code. The spec comments name the Go function for each action.

## What the model has

- The API server: one WorkflowTaskSet and one WorkflowTaskResult (the claim) for each node. Each has a UID. Deletes and patches use the UID as a precondition.
- The controller: a reconcile copies the persisted workflow status, makes API calls, and then persists its copy. With `LostWrite`, the write can be lost (a crash, or an error that is not a conflict). The actions are: `Enqueue` (create or adopt), `replaceOtherVersionTask` (`Drop`, then a new `Enqueue`), ingest (`applyPooledResult`, `Discard`), `releasePooledTasks`, `checkClaimedTask` with `claimantGone`'s restart rule, `checkTaskSetLost`, `ackPooledTasks`, and one retry node.
- The worker container: candidates, `Claim` (create the result, then read the TaskSet; withdraw if it is gone), offer to main, stop on interrupt or lost claim, `Complete`, crash, restart, and `RecoverPool` (`settleCurrent`, then `FailOwn`).
- The main container (`emissary --loop`): take the offered task, run it, finish. It continues when the worker container restarts.

## Not in the model

Informer lag (the code waits for it with grace periods), leases and deadlines (time), SIGTERM release, pod deletion, multiple workflows, the pool controller, and the emissary's own crash. Each ack is one atomic step over all nodes.

## Properties

| Property | Meaning |
|---|---|
| `TypeOK` | Types. |
| `FinishedNodeNotRunning` | A node that the persisted status has finished has no task that runs. |
| `AtMostOneRunning` | No two attempts of the step run at the same time. |
| `RunningClaimHeld` | A task that main runs keeps its claim (or the claim is interrupted). |
| `OutputsToRightTask` | A node succeeds only from a claim on the TaskSet that its ledger records. |

## Results

Run one config: `make fv-tlc SPEC=hack/fv/tla/dispatch/PooledDispatch.tla CFG=hack/fv/tla/dispatch/<Config>.cfg`. `make fv-check` runs all configs and checks the expected result of each one. TLC runs with one worker.

| Config | Settings | Result |
|---|---|---|
| `Baseline` | 2 pods, old-version task replaced, retry, no lost write, no crash | Pass: 7,260 states, 2,579 distinct, 2 s |
| `LostWriteAdopt` | 2 pods, lost writes, retry, no replacement | Pass: 1,065 states, 346 distinct, 1 s |
| `ReplaceLostWrite` | 1 pod, replacement and lost write | `RunningClaimHeld` fails: 607 states, 13 steps |
| `ReplaceLostWriteEnded` | same, `FinishedNodeNotRunning` only | Fails: 755 states, 14 steps |
| `WorkerCrashLoop` | 2 pods, worker crash, retry | `FinishedNodeNotRunning` fails: 3,347 states, 13 steps |
| `WorkerCrashLoopDoubleRun` | same, `AtMostOneRunning` only | Fails: 22,037 states, 18 steps |

What passed: with no lost write and no worker crash, all five properties hold. This includes a replacement that races a worker's claim (`Drop` then the live read, `settleRacedClaim`), two workers that race for one TaskSet, and the withdrawal of a claim on a deleted TaskSet. With lost writes and no replacement, adoption of the TaskSet keeps all five properties.

Bugs (in `docs/bugs/`). No Go test reproduces them yet:

- `lost-status-write-after-version-replace-orphans-pooled-taskset.md`
- `worker-restart-ends-pooled-node-while-main-runs-its-task.md`
