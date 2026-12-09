# Replace stops the workflow that the same run has just made, so a CronWorkflow workflow ends with "Stopped with strategy 'Terminate'" after a few seconds

- Issue: https://github.com/argoproj/argo-workflows/issues/14022
- Still possible on main: yes (main at f75d4576c). The code path is the same as in v3.6.2.

## Property

Replace never stops the workflow of the run that does the replacing (`NoSelfTerminate`). Model: `hack/fv/tla/cron/CronWf.tla`.

## Cause

`syncAll` (every 10 s, `controller.go:134`) adds every running child workflow that is not in `status.active` (`operator.go:397-401`) and patches the list (`operator.go:200`). `syncAll` can run between the `Create` of the workflow of slot T and the status patch of the run that created it (`operator.go:138`, `operator.go:196`). Then `status.active` lists the workflow of T, but `lastScheduledTime` is still T-1.

The patch fires the informer. `processNextCronItem` reads the CronWorkflow, and `shouldOutstandingWorkflowsBeRun` finds T missed because it is inside `startingDeadlineSeconds` (`operator.go:348-385`). It calls `run(T)` (`operator.go:336-345`).

`run(T)` uses concurrencyPolicy Replace and finds an active workflow. It calls `terminateOutstandingWorkflows` (`operator.go:301-315`, `operator.go:317-333`). The active list holds the workflow of T, so the run stops the workflow it is about to submit again. `Create` then returns `AlreadyExists`. The workflow of T ends with `Stopped with strategy 'Terminate'`, and the next workflow has no reason to be there.

The log of the report matches: two `stopping 'monitor-argo-workflows-1734498000'` lines at 05:00:00.28 and 05:00:00.41, for the workflow that was created at 05:00:00.15, and a `Conflict` on the workflow update at 05:00:00.43. The reporter's settings (`Replace`, `startingDeadlineSeconds: 60`, a cron every 10 minutes) are what this needs. A comment on the issue asks if something else stopped the workflow; the log shows the stop was done by the CronWorkflow controller.

## Trace

`ReplaceSelf.cfg`, policy Replace, slots 1 and 2.

| Step | Model action | Go code |
|---|---|---|
| 1 | `Fire(1)`, `Patch`: slot 1 runs, status `lastScheduledTime` 1, active `{1}` | `operator.go:138`, `operator.go:196` |
| 2 | `Tick`, `Fire(2)`: the job copy has active `{1}`. Replace stops workflow 1 and creates workflow 2. The patch of this run is still to come. | `operator.go:301-333`, `operator.go:138` |
| 3 | `SyncAll`: workflow 2 runs and is not in the list, so active becomes `{2}` | `controller.go:268`, `operator.go:397-401`, `operator.go:200` |
| 4 | `DeliverCron`, `Process`: the cache has `lastScheduledTime` 1 and active `{2}`. Slot 2 is missed. | `controller.go:148-196`, `operator.go:348-385` |
| 5 | `RunStep` of the queue worker: Replace stops workflow 2, the workflow of the same run. **`selfKilled`** | `operator.go:301-333` |

## Go test

`TestFVReplaceDoesNotStopItsOwnWorkflow` in `workflow/cron/fv_cron_test.go`.
Run: `KUBECONFIG=/dev/null go test -tags fv -run TestFVReplaceDoesNotStopItsOwnWorkflow ./workflow/cron/`.
The test has an active list with the workflow of T, `lastScheduledTime` T-1 and Replace, and calls `woc.run(ctx, T)`.
On main it fails: `Should be empty, but was Terminate: Replace stopped the workflow of the run that is doing the replacing`.

## Proposed fix

Commit 260ea8811. In `run()`, before `enforceRuntimePolicy`, return if the workflow of this scheduled time is already in `status.active`, and record the scheduled time:

```go
childName := getChildWorkflowName(woc.cronWf.Name, scheduledRuntime)
for _, ref := range woc.cronWf.Status.Active {
	if ref.Name == childName {
		woc.recordScheduledTime(scheduledRuntime)
		return
	}
}
```

## Evidence for the fix

- Model: `ReplaceSelfFixed.cfg` (`FIX_OWN = TRUE`) passes (2,212 states, 3 s). `ReplaceSelf.cfg` still fails.
- Go test: passes with the fix.
- `make fv-check`: all configs give their expected result.

## Confidence

medium. The trace and the log fit each other, and the Go test shows that the code stops its own workflow when the active list has it. The model cannot show how `syncAll` got the workflow into the list in the report, because the report has no cluster log of the status patches. Another cause for the same message (a user or another controller that stops the workflow) is not ruled out for this one report. The fix does not cover a run that is not yet in the active list when a second run of the same slot starts: that one gets `AlreadyExists`, and Replace stops the older workflow of slot T-1 twice, which is harmless.
