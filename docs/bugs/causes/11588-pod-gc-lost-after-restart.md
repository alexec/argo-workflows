# A finished pod of a completed workflow stays when the controller loses its cleanup request

- Issue: https://github.com/argoproj/argo-workflows/issues/11588
- Still possible on main: partly (main at f0cea270d). The reported cause in v3.4.9 is not found. A different path with the same symptom is possible on main.

## Property

A finished pod of a completed workflow always has a cleanup that is queued, about to be queued, or about to be decided by a pod event (`NoLeakedPod` in `hack/fv/tla/podgc/PodGC.tla`).

## Cause

The pod cleanup is edge-triggered, and the state that triggers it is in memory:

1. A pod is queued for cleanup only in `persistUpdates`, after the workflow update succeeds (`workflow/controller/operator.go:926`, `queuePodsForCleanup`, `pod_cleanup.go:24`). The queue is `Controller.cleanupRequests` and a rate-limited workqueue (`workflow/controller/pod/queue.go:112`).
2. When the workflow is completed, the label `completed=true` is set. The workflow informer handler then rejects the workflow (`controller.go:1436`-`1438`, `reconciliationNeeded` at `:1280`), and `processNextItem` skips it (`:1116`). The workflow is not reconciled again, so `queuePodsForCleanup` does not run again.
3. With `OnPodCompletion` the pod is deleted and never labelled `completed=true`, so it stays in the pod informer (`pod/controller.go:311`, selector `completed=false`).
4. If the controller restarts between the update and the delete (or after the update and before `queuePodsForCleanup`), the queue is empty. The only event left is the Add event of the pod. `commonPodEvent` (`pod/controller.go:234`) acts only for a deleting pod or an orphaned pod (workflow gone). The workflow still exists, so it does nothing. The pod stays until the workflow is deleted.

The same loss happens when the delete fails with an error that is neither transient nor a conflict (see `17865-pod-cleanup-dropped-on-server-error.md`).

The issue reports that pods stay in 1-5% of the workflows on v3.4.9 without a restart, with duplicate exit handlers and many 409 conflicts on the workflow. I do not know the code of v3.4.9 well enough to give the cause for that case, and I did not reproduce it. The 409 conflicts and the duplicate exit handler suggest a lost write of the workflow status (the node of the pod is not in the persisted status). On main a pod whose node is not in the status is skipped by `queuePodsForCleanup` (`pod_cleanup.go:38-43`, "was unable to obtain node for nodeID"), and then it has the same problem. The model has no lost write.

## Trace

Config `Restart.cfg`, invariant `NoLeakedPod`, 5 states.

| Step | Model action | Go code |
|---|---|---|
| 1 | `PodFinishes` | pod informer event, `pod/controller.go:97` (`UpdateFunc`) |
| 2 | `Persist`: the workflow is completed and persisted | `operator.go:872` (`wfClient.Update`) |
| 3 | `Restart`: the queue is empty, every pod gets an Add event | new process; `pod/controller.go:89` (`AddFunc`) |
| 4 | `HandlePodEvent`: no action, because the workflow exists | `pod/controller.go:234` `commonPodEvent` (cases `deleting`, `podOrphaned`) |
| 5 | The pod is finished, the workflow is completed, nothing is queued | `NoLeakedPod` fails |

## Go test

`TestFVPodOfCompletedWorkflowIsQueuedAfterRestart` in `workflow/controller/pod/fv_podgc_test.go` (sub-tests for `OnPodCompletion`, `OnWorkflowCompletion`, `OnPodSuccess`). Command: `go test -tags fv -run TestFVPodOfCompletedWorkflowIsQueuedAfterRestart ./workflow/controller/pod/`. On main it fails for all three strategies:

```text
--- FAIL: TestFVPodOfCompletedWorkflowIsQueuedAfterRestart/OnPodCompletion
    Messages:   the pod of a completed workflow stays: nothing queued its deletion after the restart
```

`TestFVPodOfRunningWorkflowIsNotQueuedByEvent` passes: the fix does not touch a pod of a running workflow.

## Proposed fix

Commit `1874021db` on branch `fv/podgc-sync`. In `commonPodEvent`, add a default case: when the workflow of the pod exists and has the label `completed=true`, and the strategy in the pod annotation deletes a finished pod, queue `deletePod`. The existing code that follows applies the delay from the annotation (`deleteDelayDuration`). The helper `podGCDeletesFinishedPod` has the rule for each strategy (`OnWorkflowSuccess` uses `status.phase` of the workflow).

## Evidence for the fix

- Model: `RestartFixed.cfg` passes (33 states generated, 14 distinct). `Restart.cfg` still fails. `AllFixed.cfg` (restart and delete errors, both fixes) passes.
- Go test: passes with the fix. `go test ./workflow/controller/pod/` and the PodGC tests of `workflow/controller` pass.
- `make fv-check`: all configs give their expected result.

## Confidence

low for the issue (the reported cause on v3.4.9 is not found; the fix covers a different path that gives the same symptom). high that the path on main is real: model, code and test agree. The model has one pod and one workflow, no delay, and no lost write of the workflow status.
