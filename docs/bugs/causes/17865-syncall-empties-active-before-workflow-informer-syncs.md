# After a controller restart, syncAll removes every entry of status.active, so Forbid starts a second workflow while the first one runs

- Issue: https://github.com/argoproj/argo-workflows/issues/17865 (found by the Cron group; it has no issue of its own)
- Still possible on main: yes (main at f75d4576c).

## Property

Forbid never has two active workflows (`ForbidAtMostOneActive`). Model: `hack/fv/tla/cron/CronWf.tla`.

## Cause

`Controller.Run` starts the workflow informer with `go wfInformer.Run(...)` (`workflow/cron/controller.go:125`) and does not wait for it to sync. The same call starts `syncAll` at once (`controller.go:134`: `wait.UntilWithContext` runs the function first). `syncAll` calls `cc.wfLister.List()` (`controller.go:273`). `workflowLister.List` lists the store and never returns an error (`workflow/util/util.go:113`), so before the first list it returns an empty list with no error.

`reconcileActiveWfs` takes the empty list as "no workflow exists". Each entry of `status.active` is "not found", so it is removed (`operator.go:405-420`), and `persistCurrentWorkflowStatus` patches `active` to `null` (`operator.go:200`). Forbid and Replace read `status.active` (`operator.go:295-305`). The next schedule, or a missed slot, then starts a second workflow while the first one runs.

The window is the time between the start of the controller and the end of the first list of all workflows with the cron label. It is longer in a cluster with many workflows. The same happens after a loss of the lease (`cmd/workflow-controller/main.go:185`), because the cron controller starts again with new informers. The window of a lagging workflow informer without a restart (the informer has not seen a new workflow yet) is a second, smaller case of the same empty-list reading: `syncAll` removes the new workflow from the list until the next `syncAll`.

A second part: after a restart, a workflow whose status patch was lost (a restart between `Create` and the patch) is not in `status.active`. The first queue-worker run can start before the first `syncAll` puts it back.

## Trace

`RestartForbid.cfg`, policy Forbid, slots 1 and 2, one restart.

| Step | Model action | Go code |
|---|---|---|
| 1 | `Fire(1)`, `Patch`: workflow 1 runs, status active `{1}` | `operator.go:138`, `operator.go:196` |
| 2 | `SyncAll` with a workflow cache that does not list workflow 1 yet: active becomes `{}` | `controller.go:268-273`, `operator.go:405-420` |
| 3 | `Restart`: the workflow informer is not synced | `controller.go:125` |
| 4 | `DeliverCron`, `Process`: the cron job holds active `{}` | `controller.go:148-215` |
| 5 | `Tick`, `Fire(2)`: Forbid sees no active workflow and creates workflow 2 while workflow 1 runs. **Two active workflows.** | `operator.go:295-299`, `operator.go:138` |

(The trace of the model has the cache that does not list workflow 1 before the restart; after the restart the cache is empty in the same way.)

## Go test

`TestFVSyncAllKeepsActiveWhileWorkflowInformerIsNotSynced` in `workflow/cron/fv_cron_test.go`.
Run: `KUBECONFIG=/dev/null go test -tags fv -run TestFVSyncAllKeepsActiveWhileWorkflowInformerIsNotSynced ./workflow/cron/`.
The test has a CronWorkflow with one active workflow and a workflow informer that has not synced (its store is empty), and calls `syncAll`.
On main it fails: `"[]" should have 1 item(s), but has 0: syncAll emptied status.active from a workflow list that was not synced`.

## Proposed fix

Commit 89a6041d2 (two changes):

1. `workflowLister.List` returns an error while `!informer.HasSynced()` (`workflow/util/util.go`). `syncAll` already returns when `List` returns an error.
2. `Controller.Run` waits for both informers with `cache.WaitForCacheSync` and runs `syncAll` once before it starts the periodic `syncAll` and the workers (`workflow/cron/controller.go`). So the first run after a restart sees the status that matches the workflows.

## Evidence for the fix

- Model: `RestartForbidFixed.cfg` (`FIX_WAIT_SYNC = TRUE`, restarts in the middle of a run) passes (22,111 states, 3 s). `RestartForbid.cfg` still fails.
- Go test: passes with the fix.
- `make fv-check`: all configs give their expected result.

## Confidence

medium. The Go test shows the empty list and the removal on the real `syncAll`. The model has the first `syncAll` before the workers start as one condition (`reconciled`). The fix does not remove the window where the informer cache of the CronWorkflow is behind the patch of that first `syncAll`; the model assumes the cache catches up before the next slot. Nobody has reported this as a bug on its own, so the real frequency is not known.
