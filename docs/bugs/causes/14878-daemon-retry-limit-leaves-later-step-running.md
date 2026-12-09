# When a daemon reaches its retry limit, the template and the workflow fail while a later step is still Running, and that step is never updated.

- Issue: https://github.com/argoproj/argo-workflows/issues/14878
- Still possible on main: yes (main at f0cea270d)

## Property

A workflow that has ended has no node that is Running. In the model this is `NoRunningNodeInEndedWorkflow`. It fails in `hack/fv/tla/stuckrunning/StepsDaemon.cfg`.

## Cause

A step after a daemon step starts at once, beside the daemon: the daemon's group is done when the daemon runs.
`Engine.assessStepGroups` (`workflow/controller/engine.go:323`) derives each group again at every operation. The template is Failed at the first group that failed, "although the group, already recorded, keeps its phase".
When the daemon dies and its Retry node reaches "No more retries left", group `[0]` fails. The template and then the workflow become Failed while group `[1]` and its pod are still Running or Pending.
`markWorkflowFailed` sets the `completed=true` label. The informer filter then rejects the workflow (`controller.go:1280`), so the pod events of the later step cause no reconcile.
The node of the later step stays Running (or Pending) in the status for ever. The pod itself ends later: "only a visual issue", as in the report. If the pod is long, it runs unattended after the workflow has ended.

`Engine.finalize` (`engine.go:688`) has the same rule for hooks: it waits for hook nodes that are not fulfilled, with the same reason in a comment. Steps groups have no such wait.

A second effect: if the daemon pod is deleted (the reporter's way), the node becomes Error ("pod deleted"), the Retry node stays Running and no new attempt starts. The group is already done, so no operation visits the Retry node. See the test `TestFVDeletedDaemonPodIsRetried`. This effect has no fix in this branch.

## Trace

| Step | Model action | Go code |
|---|---|---|
| 1 | `DaemonDies` (attempt 1) | pod reconciliation, `operator.go` `assessNodeStatus` |
| 2 | `Retry` (attempt 2, 3) | `processNodeRetries` |
| 3 | `DaemonDies`, `Retry`: Retry node Failed "No more retries left" | `processNodeRetries` |
| 4 | `Reconcile`: template Failed, workflow Failed, `nodeWork` is Running | `engine.go:323-340`, `engine.go:688`, `markWorkflowFailed` |
| 5 | `WorkExits`, no `WorkRecorded` | workflow rejected by the informer filter, `controller.go:1280` |

## Go test

`TestFVWorkflowEndsWhileStepAfterDaemonRuns` in `workflow/controller/fv_stuckrunning_test.go`.
Command: `go test -tags fv -run TestFVWorkflowEndsWhileStepAfterDaemonRuns ./workflow/controller/`.
On main it fails: `node fv-daemon[1].work is Pending though the workflow is Failed: nothing reconciles it any more`.
`TestFVDeletedDaemonPodIsRetried` fails on main: `key was not found for fv-daemon[0].monitor(1)`.

## Proposed fix

No commit: the fail-fast is deliberate. `TestRegressionR4_C50_StepsDaemonDiesTrajectory` and `TestRegressionR4_P16_DaemonDiesAfterGroupSucceeded` require that the Steps node and the workflow fail at once when the daemon dies, while a later group runs. The maintainers must choose:

- Option A, wait (the model constant `WAIT_FOR_LATER_GROUPS = TRUE`): the template fails when no group runs. In `Engine.assessStepGroups`, track a group that has a node and is not done. When the template would be Failed and such a group exists, return Running. The change is 12 lines. It passes `TestFVWorkflowEndsWhileStepAfterDaemonRuns`, but the two tests above must then expect Failed only after the later step has ended. The patch is below.
- Option B, keep the fail-fast: when the workflow ends, mark each node that is not fulfilled (here `fv-daemon[1]` and `fv-daemon[1].work`) and stop its pod, as `killDaemonedChildren` does for daemons. This is larger, and it has no model yet.

```diff
@@ func (e *Engine) assessStepGroups
 	phase, message := wfv1.NodeSucceeded, ""
+	groupRunning := false
 	for i, stepGroup := range e.tmpl.Steps {
 		...
 		groupPhase, groupMessage, done := e.assessStepGroup(ctx, i)
+		if _, err := e.woc.wf.GetNodeByName(e.stepGroupNodeNameAt(i)); err == nil && !done {
+			groupRunning = true
+		}
 		switch {
 		...
 	}
+	if phase.FailedOrError() && groupRunning {
+		return wfv1.NodeRunning, ""
+	}
 	return phase, message
```

## Evidence for the fix

- Model: `StepsDaemonFixed.cfg` (option A) passes (54 states). `StepsDaemon.cfg` still fails.
- Go test: with option A, `TestFVWorkflowEndsWhileStepAfterDaemonRuns` passes. Two existing regression tests (C50, P16) fail, as they encode the fail-fast.

## Confidence

medium-high. The Go test shows the node in a workflow that has ended, as in the report's screenshot. The reporter's exact path (pod deletion and the UI) is not tested. The reporter says the pod is not running, so the pod ended after the workflow failed.
Severity: Low (a wrong display, and a pod that nothing stops). The fix keeps a failed workflow Running for the time of the later step.
