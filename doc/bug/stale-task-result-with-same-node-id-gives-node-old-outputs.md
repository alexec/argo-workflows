# A task result left by an earlier run with the same node ID gives the new node its old outputs

## Component

Workflow controller (task-result reconciliation) and executor (result sink).

- `workflow/controller/taskresult.go:186-246` (`taskResultReconciliation`: merges each result in the workflow-name index into the node with the same ID)
- `workflow/controller/indexes/workflow_index.go:12-22` (the index is by the workflow-name label only)
- `pkg/apis/workflow/v1alpha1/workflow_types.go:3940-3947` (`NodeID`: a hash of the workflow name and the node name, the same for each run)
- `workflow/executor/sink.go:113-115`, `:286-307` (`Start`: on `AlreadyExists`, a merge patch with no labels)
- `workflow/controller/operator.go:936-951` (`deleteTaskResults`: best effort, `ResourceVersion: "0"`, only when the workflow completes)

## Property that fails

`NodeNeverStale` and `NoStaleOutputs`: a node, and a dependant that reads it, never get the outputs of another run.

## How an old result can be there

A `WorkflowTaskResult` is named after the node ID. The node ID is `<workflow name>-<fnv32(node name)>`, so it is the same for the same node in each run of a workflow with the same name. An old result is there when:

- a running workflow is deleted and a workflow with the same name is made again (for example, `kubectl delete` then `kubectl create -f`, or `argo submit --name`). The old results are deleted only by the Kubernetes garbage collector through the owner reference, at some later time. The controller does not delete them (`deleteTaskResults` runs only for a workflow that completes, `operator.go:912-917`).
- `argo retry` re-runs a node with the same name, and the result of its earlier run was not deleted. `deleteTaskResults` is best effort: it lists with `ResourceVersion: "0"` (its comment says "It's possible for this to miss some resources"), and an error is only logged. `FormulateRetryWorkflow` does not delete results. These results have the same owner UID, so the garbage collector never deletes them.

The controller does not compare the owner UID of a result with the workflow UID. The informer index (`MetaWorkflowIndexFunc`) uses the workflow-name label only.

## Counterexample (TLC, config `Stale`)

The old result has `report-outputs-completed=true` and outputs `old`. The template declares outputs, so the declared-outputs gate is on.

1. `Init`: the API server and the result informer have the old result (label `true`, outputs `old`). The new node is Pending, `TaskResultSynced = true` (`operator.go:3073-3075`).
2. `Reconcile`: `taskresult.go:211` marks the node's result complete. `taskresult.go:238-245` copies the old outputs into the new node. `NodeNeverStale` fails here.
3. `ExecStart`: the new executor's `Start` calls `create`, gets `AlreadyExists`, and merge-patches an empty result with no labels (`sink.go:288-291`). The label stays `true` and the old outputs stay.
4. `ExecFinalize`, `ExecExit`: the new run writes its outputs and the pod succeeds.
5. `SyncPodInformer`: the pod informer shows Succeeded before the result informer shows the final write.
6. `Reconcile`: the node has outputs (the old ones), so the declared-outputs gate (`operator.go:1847-1861`) does not hold the phase. `TaskResultSynced` is true, so the hold at `operator.go:1330` does not apply. The node is Succeeded and fulfilled with the old outputs. A dependant starts and reads `old`. `NoStaleOutputs` fails.

Also, the final write is a JSON merge patch onto the old object. An output field of the old run that the new run does not write (for example `outputs.result`, or `outputs.parameters` when the new run has none) stays in the result after the new run finishes. So the old value can stay even after the result informer catches up.

## Impact

A dependant step or task can get the outputs of a run that was deleted, or of an earlier attempt, with no error. The node can also complete before its own outputs are written, because the old label `true` makes the controller think that the outputs are complete. The fast-completion path also uses it: `nodeCompletedByPodUpdate` and `podOutputsFinalized` (`taskresult.go:96-125`) read the same old label.

## Why existing tests miss it

The controller tests make each result in the test, for the workflow under test. No test makes a result with a node ID of the workflow before the workflow runs, or with a different owner UID. No executor test of `taskResultSink` makes `Create` return `AlreadyExists`, so no test checks what the placeholder does to a result that is already there.

## How to reproduce

- Spec: `~/argo-fv/taskresult/TaskResult.tla`, config `Stale.cfg`.
- Command: `~/argo-fv/taskresult/run.sh Stale`
- TLC result: `Invariant NodeNeverStale is violated` after 2 steps (Init, Reconcile): 5 states generated, 5 distinct states, under 1 s (one worker). The trace is steps 1-2 above.
- Go test (throwaway, not in the repo): `TestTLA_StaleResultFromSameNameWorkflow` in `/tmp/argo-tla-repro/zz_tla_repro_test.go`. Copy it to `workflow/controller/` and run `go test -tags tlarepro -run TestTLA_StaleResultFromSameNameWorkflow ./workflow/controller/`. Result: it fails as the bug says. While `gen` is still Running, its node already has `outputs.result = "old-run"` from the old result. After the pod succeeds, `gen` is Succeeded with `old-run`, and the dependant `use` gets a pod whose main command is `echo old-run`.

## Confidence

Confirmed by test (controller with fake clients and real informers) and by TLC. The executor step (step 3: the placeholder keeps the old label) is confirmed by reading `sink.go:288-291` only.
