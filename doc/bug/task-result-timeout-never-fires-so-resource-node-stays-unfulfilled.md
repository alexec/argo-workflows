# The task-result timeout never fires, so a killed resource pod keeps its workflow Running for ever

## Component

Workflow controller, task-result reconciliation.

- `workflow/controller/taskresult.go:208-236` (the `TASK_RESULT_TIMEOUT_DURATION` rescue)
- `pkg/apis/workflow/v1alpha1/workflow_types.go:2273-2288` (`MarkTaskResultIncomplete`) and `:2682-2688` (`NodeStatus.Completed`)
- `workflow/controller/operator.go:1784-1817` (the two other rescues: aux container exit code, Evicted)
- `workflow/controller/workflowpod_derive.go:417` (resource and data pods have no aux container)
- `workflow/executor/resource.go:39` (the resource main writes the placeholder)

## Property that fails

`EventuallyFulfilled`: when the pod of a node has finished, the node is eventually fulfilled, so the workflow can complete.

`docs/environment-variables.md:54` says that `TASK_RESULT_TIMEOUT_DURATION` (default 10m) is "the duration of time before a node is marked completed but the `taskresult` has not arrived yet ... used when a `taskresult` hasn't arrived but the pod is still around". The code cannot do this for a pod node.

## Why the rescue cannot fire

In `taskResultReconciliation`, for a result with `report-outputs-completed=false`:

1. `taskresult.go:214` calls `MarkTaskResultIncomplete`. `TaskResultsCompletionStatus` is nil for each workflow that the current controller makes (no code sets it), so this sets `node.TaskResultSynced = false` (`workflow_types.go:2284-2287`).
2. `taskresult.go:218` reads the node again (`old`), after step 1.
3. `taskresult.go:224` tests `label == "false" && old.Completed()`. `NodeStatus.Completed()` is `Phase.Completed() && TaskResultSynced` (`workflow_types.go:2682-2688`). `TaskResultSynced` is false from step 1, so the condition is always false.

So the branch at `taskresult.go:224-236` (both `RECENTLY_DELETED_POD_DURATION` and `TASK_RESULT_TIMEOUT_DURATION`) runs only for nodes whose `TaskResultSynced` is nil (daemon pods) or for old workflows that have `TaskResultsCompletionStatus`. For an ordinary pod node it is dead code.

## Counterexample (TLC, config `ResourceCrash`)

A resource template whose logs are not archived. Its pod has only `main`, which is `argoexec resource`.

1. `ExecStart`: main writes the placeholder result, label `false` (`resource.go:39` → `sink.go:113`).
2. `SyncResultInformer`: the controller's result informer gets the placeholder.
3. `Reconcile`: `taskresult.go:214` sets `TaskResultSynced = false`. The node goes to Running.
4. `ExecCrash_`: main is OOM-killed (exit 137) before `finalizeResourceOutput`. The pod goes to Failed. The result keeps label `false` for ever.
5. `SyncPodInformer`, `Reconcile`: `assessNodeStatus` sets the node to Failed. There is no `wait` or `supervisor` container, so the aux-container rescue (`operator.go:1784-1804`) does not apply. The pod reason is not `Evicted`, so the Evicted rescue (`operator.go:1807-1817`) does not apply. `podReconciliation` stores Failed with `TaskResultSynced = false` (`operator.go:1342`).
6. `TimePasses`: `TASK_RESULT_TIMEOUT_DURATION` has passed.
7. `Reconcile` (repeats with no change): `taskresult.go:224` is false (see above). The pod is still there, so the missing-pod path (`operator.go:1380-1407`) does not apply.

The node is Failed but not fulfilled for ever. `TaskResultsInProgress()` is true, so `markWorkflowPhase` (`operator.go:2726`) does not complete the workflow. The workflow stays Running. Its pod is not cleaned up, because pod cleanup needs a fulfilled node (`pod_cleanup.go:44`).

## Other ways to reach it

- A data template pod (no aux container) if its main dies after a placeholder write.
- A resource pod on a node that has a graceful node shutdown: the pod is Failed with reason `Terminated`, not `Evicted`.

## Impact

The workflow does not complete, so its exit handler does not run, and its pod is not cleaned up. Anything that waits for the workflow to complete (for example a lock it holds) also waits. No reconcile ends it (the test shows this). I did not check whether `argo stop`, `argo terminate` or a workflow deadline ends it: `markWorkflowPhase` refuses completion while `TaskResultsInProgress()` is true, so they may not. The documented 10-minute timeout gives a false expectation.

## Why existing tests miss it

`TestRegressionR4_C28_PodDeletedWhileFailedUnsynced` (`engine_regression_r4_test.go:6347`) sets `TASK_RESULT_TIMEOUT_DURATION=0s`, but then deletes the pod. The missing-pod path completes the node, not the timeout. No test keeps the pod and waits for the timeout. The tests that set `TaskResultsCompletionStatus` use the old status form, where `MarkTaskResultIncomplete` does not change `TaskResultSynced`.

## How to reproduce

- Spec: `~/argo-fv/taskresult/TaskResult.tla`, config `ResourceCrash.cfg`.
- Command: `~/argo-fv/taskresult/run.sh ResourceCrash`
- TLC result: `Temporal property EventuallyFulfilled was violated`: 412 states generated, 174 distinct states, depth 9, under 1 s (one worker). The trace is ExecStart, ExecCrash_, SyncPodInformer, SyncResultInformer, Reconcile, TimePasses, then stuttering, with the node Failed and `synced = FALSE`.
- With the rescue that tests the phase only (`FixTimeout = TRUE`, config `ResourceCrashFixed.cfg`), TLC finds no error: 787 states generated, 318 distinct states.
- Go test (throwaway, not in the repo): `TestTLA_ResourcePodKilledAfterPlaceholder` in `/tmp/argo-tla-repro/zz_tla_repro_test.go`. Copy it to `workflow/controller/` and run `go test -tags tlarepro -run TestTLA_ResourcePodKilledAfterPlaceholder ./workflow/controller/`. Result: it fails as the bug says. The pod has only the `main` container. With `TASK_RESULT_TIMEOUT_DURATION=0s` and five more reconciles, the node is `Failed`, `TaskResultSynced=false`, not fulfilled, and the workflow is still `Running`.

## Confidence

Confirmed by test (controller with fake clients and real informers) and by TLC. That a real `argoexec resource` can be killed after its placeholder write and before `finalizeResourceOutput` is from reading `resource.go:38-45` and `roles.go` (ResourceContainerRole).
