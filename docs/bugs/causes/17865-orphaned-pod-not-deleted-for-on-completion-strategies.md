# A pod of a deleted workflow is not deleted when the strategy is OnPodCompletion or OnWorkflowCompletion

- Issue: https://github.com/argoproj/argo-workflows/issues/17865 (found while checking #11588; no own issue)
- Still possible on main: yes (main at f0cea270d)

## Property

For a pod whose workflow is gone, the strategy in the pod annotation decides the deletion. A finished pod with the strategy `OnPodCompletion` or `OnWorkflowCompletion` is deleted, as it is with `OnPodSuccess` (`NoLeakedPod`, same idea as in `PodGC.tla`, for a workflow that does not exist).

## Cause

`commonPodEvent` has this switch for an orphaned pod (`workflow/controller/pod/controller.go`, before the fix):

```go
switch {
case podGC.Strategy == wfv1.PodGCOnWorkflowCompletion:
case podGC.Strategy == wfv1.PodGCOnPodCompletion:
case podGC.Strategy == wfv1.PodGCOnPodSuccess && pod.Status.Phase == apiv1.PodSucceeded:
    action = deletePod
}
```

Go does not fall through, so the first two cases do nothing. Only `OnPodSuccess` queues a delete. The code that follows the switch (delay from the pod transition time: "The workflow is gone, we have no idea when that happened") shows that the author meant all three cases to delete. Kubernetes garbage collection removes most orphaned pods through the owner reference, so the effect is small: it shows when the workflow is deleted with orphan propagation, or the pod has no owner reference to the workflow.

## Trace

No TLA+ model: the defect is one statement. The test below shows it on the real code.

## Go test

`TestFVOrphanedPodIsQueuedForOnCompletionStrategies` in `workflow/controller/pod/fv_podgc_test.go`. Command: `go test -tags fv -run TestFVOrphanedPodIsQueuedForOnCompletionStrategies ./workflow/controller/pod/`. On main it fails for `OnPodCompletion` and `OnWorkflowCompletion`:

```text
--- FAIL: TestFVOrphanedPodIsQueuedForOnCompletionStrategies/OnPodCompletion
    Messages:   the orphaned pod stays
```

## Proposed fix

Commit `4f622d3dd` on branch `fv/podgc-sync` (same commit as the fix for #11588): the orphaned branch calls `podGCDeletesFinishedPod`. For `OnPodCompletion` and `OnWorkflowCompletion` it deletes a pod that has ended (`Succeeded` or `Failed`).

## Evidence for the fix

- Go test: passes with the fix. `OnPodSuccess` behaves as before.
- `make fv-check`: all configs give their expected result.

## Confidence

medium. The code is clear, and the test confirms the behavior. It is not certain that the empty cases are a mistake and not a decision: no test or comment says so. If it is a decision, delete the first hunk of the fix.
