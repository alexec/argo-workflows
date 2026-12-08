# TLA+ model: task results, pod reconciliation and node completion

`TaskResult.tla` models one pod node of an Argo workflow (argo-workflows at 2f3bc673f):

- The executor's `ResultSink` (`workflow/executor/sink.go`): `Start` writes the placeholder (create, or merge-patch with no labels on `AlreadyExists`), `Finalize` writes the outputs and `report-outputs-completed=true` in one write, then the process exits. The executor can be killed (OOM, SIGKILL) after the placeholder.
- The pod: with an aux container (`wait` or `supervisor`), or without one (resource and data pods, `workflowpod_derive.go:417`).
- Two independent informers (pods, task results). Each one gives the latest object at any time, so either one can be behind the other.
- The controller's reconcile: `taskResultReconciliation` (`taskresult.go:186-266`), then `podReconciliation`/`assessNodeStatus` (`operator.go:1287-1408`, `1599-1900`), including the aux-container rescue, the Evicted rescue, the declared-outputs gate, the "Succeeded but result incomplete" hold, the missing-pod `markNodeError`, and the `TASK_RESULT_TIMEOUT_DURATION` rescue.
- A dependant that runs once the node is fulfilled and Succeeded, and reads the node's outputs.
- A result that is already there with the same node ID (a deleted workflow with the same name whose owner GC is not done, or a result that `deleteTaskResults` missed before `argo retry`).
- Time: `elapsed` says that `TASK_RESULT_TIMEOUT_DURATION` has passed.

Each action is one write or one read of shared state. Constants switch real behaviours on and off (see the top of the spec).

## Properties

| Property | Kind | Meaning |
|---|---|---|
| `DependantSeesOutputs` | invariant | A dependant of a node whose main succeeded reads this run's outputs. |
| `NoStaleOutputs` | invariant | A dependant never reads the outputs of another run. |
| `NodeNeverStale` | invariant | The node never holds the outputs of another run. |
| `EventuallyFulfilled` | liveness | When the pod has finished or is gone, the node is eventually fulfilled, so the workflow can complete. |

## Configurations and results

Run one config: `make fv-tlc SPEC=hack/fv/tla/taskresult/TaskResult.tla CFG=hack/fv/tla/taskresult/<Config>.cfg`. `make fv-check` runs all configs and checks the expected result of each one.

TLC 2026-12-08, one worker, `nice -n 19`, each config under 1 s:

| Config | Constants that differ | Result | States (generated / distinct) |
|---|---|---|---|
| `Race` | no declared outputs | `DependantSeesOutputs` violated (6 states: ExecStart, ExecFinalize, ExecExit, SyncPodInformer, Reconcile) | 119 / 69 |
| `Gated` | declared outputs, pod deletable | no error | 532 / 216 |
| `Stale` | an old result with the same node ID, declared outputs | `NodeNeverStale` violated (Init, Reconcile) | 5 / 5 |
| `ResourceCrash` | no aux container, executor can crash | `EventuallyFulfilled` violated (node Failed, unsynced, stutters) | 412 / 174 |
| `ResourceCrashFixed` | as `ResourceCrash`, rescue tests the phase only | no error | 787 / 318 |
| `AuxCrash` | aux container, executor can crash, pod deletable | no error | 742 / 300 |

Model artefact removed: the first runs of `Gated`, `ResourceCrashFixed` and `AuxCrash` failed `EventuallyFulfilled` because the pod was deleted while the node was still Pending. The controller submits such a node again (`operator.go:1392-1394`), which the model does not have, so `DeletePod` now needs a node that is not Pending.

Go tests: `workflow/controller/fv_bugs_test.go`, build tag `fv` (`GOMAXPROCS=2 nice -n 19 go test -tags fv -run TestFV ./workflow/controller/`):

- `TestFVStaleResultFromSameNameWorkflow`: reproduces `Stale`. The dependant's pod runs `echo old-run`.
- `TestFVResourcePodKilledAfterPlaceholder`: reproduces `ResourceCrash`. With `TASK_RESULT_TIMEOUT_DURATION=0s` the node stays Failed and unsynced, and the workflow stays Running.
- `Race` (the test was removed; its result is kept here): a Go test reproduced the node part of `Race` only. `gen` (a script whose `outputs.result` a later step uses) is Succeeded and fulfilled with no `outputs.result` while the result informer is behind. But the dependant `use` is not dispatched with a missing or wrong value: it is not created until the result arrives. So the model's dependant is too simple, and `Race` is not a user-visible bug. No bug file for it.

## Bugs

Bug reports are in `docs/bugs/`:

- `stale-task-result-with-same-node-id-gives-node-old-outputs.md` (config `Stale`)
- `task-result-timeout-never-fires-so-resource-node-stays-unfulfilled.md` (configs `ResourceCrash`, `ResourceCrashFixed`)

## Not modelled

Daemon nodes (their `TaskResultSynced` is nil), container sets, pooled tasks, the agent (HTTP/plugin), retries inside one workflow (`name(0)`, `name(1)` have different IDs), node status offloading, and more than one node.
