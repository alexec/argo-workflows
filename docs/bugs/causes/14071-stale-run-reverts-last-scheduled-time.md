# A CronWorkflow run that ends early writes an old lastScheduledTime over a new one, so the finished run is a missed run again and the cron workflow submits a duplicate workflow

- Issue: https://github.com/argoproj/argo-workflows/issues/14071
- Still possible on main: yes, partly (main at f75d4576c). The `AlreadyExists` path of the report is fixed by 50aa01c70 (#17717). The same revert still happens on every other path that ends `run()` without a submit.

## Property

`status.lastScheduledTime` never moves back (`LSTNeverReverts`). One schedule time makes one workflow (`OnePerSchedule`). Model: `hack/fv/tla/cron/CronWf.tla`.

## Cause

Each run starts from a copy of the CronWorkflow: the cron job holds the copy from the last `processNextCronItem` (`workflow/cron/controller.go:206-215`), and the queue worker reads the informer cache (`controller.go:158-190`). The copy can be old.

`run()` ends with `defer woc.persistUpdate(ctx)` (`workflow/cron/operator.go:98`). `persistUpdate` patches the whole `status` (`operator.go:196`), with the `lastScheduledTime` of the old copy. A run that does not submit still sends it. These paths end the run without a submit: Forbid with an old active list (`operator.go:295-299`), `when` is false, `suspend`, a spec error, and a submission error.

`Run()` (the cron job, `operator.go:93`) does not take `keyLock`. Only `processNextCronItem` and `syncCronWorkflow` take it (`controller.go:157`, `controller.go:303`). So a cron-job run and a queue-worker run of the same CronWorkflow overlap. The report says this too ("no mutex lock in cron operator").

When the older patch is applied last, `lastScheduledTime` goes back. The workflow of that slot finishes and is deleted (`ttlStrategy`, history limit). Then `shouldOutstandingWorkflowsBeRun` (`operator.go:348-385`) finds the slot missed, because it is inside `startingDeadlineSeconds`, and `Create` succeeds because the name is free again (`operator.go:138`).

The other claims of the report:

- Claim 2, "timed out waiting for the condition ... already exists" is a submission error: `waitutil.Backoff` wraps the error with `%w` (`util/wait/wait.go`), and `apierrors.IsAlreadyExists` uses `errors.As`, so main treats it as `AlreadyExists`. 50aa01c70 also records the slot.
- Claim 3 (a stale informer copy and an old patch) is this cause.

## Trace

`Duplicate.cfg`, policy Forbid, slots 1 and 2, `startingDeadlineSeconds` of 3 slots, workflows are deleted after they finish.

| Step | Model action | Go code |
|---|---|---|
| 1 | `Process`: the cron job gets a copy of the cached CronWorkflow | `controller.go:206-215` |
| 2 | `Fire(1)`: slot 1 creates workflow 1 | `operator.go:97`, `operator.go:138` |
| 3 | `Patch`: `lastScheduledTime` 1, active `{1}` | `operator.go:196` |
| 4 | `Fire(2)`: the job copy still lists workflow 1 as active. Forbid skips the run. The patch is still to come. | `operator.go:295-299`, `operator.go:98` |
| 5 | `WfDone(1)`, `SyncAll`: workflow 1 is removed from `status.active` | `controller.go:268`, `operator.go:390-421` |
| 6 | `Process`: slot 2 is missed, so the queue worker creates workflow 2 | `controller.go:196`, `operator.go:336-345`, `operator.go:138` |
| 7 | `Patch` (queue worker): `lastScheduledTime` 2, active `{2}` | `operator.go:196` |
| 8 | `Patch` (the skipped run of step 4): `lastScheduledTime` 1. **The value goes back.** | `operator.go:196` |
| 9 | `WfDone(2)`, `WfGC(2)`: workflow 2 is deleted | workflow controller, TTL or history limit |
| 10 | `Process`: slot 2 is missed again, so `Create` of workflow 2 succeeds. **Two workflows for slot 2.** | `operator.go:348-385`, `operator.go:138` |

## Go test

`TestFVStaleRunDoesNotRevertLastScheduledTime` in `workflow/cron/fv_cron_test.go`.
Run: `KUBECONFIG=/dev/null go test -tags fv -run TestFVStaleRunDoesNotRevertLastScheduledTime ./workflow/cron/`.
The test sets the server to `lastScheduledTime` T2. It runs `woc.run(ctx, T2)` on a copy with T1 and an active workflow (Forbid), then reads the server.
On main it fails: `a run that did not submit moved lastScheduledTime back from 2026-12-09 04:00:00 +0000 UTC to 2026-12-09 03:00:00 +0000 UTC`.

## Proposed fix

Commit 9e35b2d38. `run()` keeps the `lastScheduledTime` it started with, and `persistUpdate` removes `lastScheduledTime` from the patch if the run did not change it:

```go
lastScheduledAtStart := woc.cronWf.Status.LastScheduledTime
defer func() { woc.persistUpdate(ctx, lastScheduledAtStart) }()
...
if lastScheduledAtStart.Equal(woc.cronWf.Status.LastScheduledTime) {
	delete(status, "lastScheduledTime")
}
```

A run that does change it (a submit, or `AlreadyExists`) still writes a value that is not older than the copy it started from. A stronger fix, `keyLock` around `Run()`, needs the controller in the operation context.

## Evidence for the fix

- Model: `LstRevertFixed.cfg` and `DuplicateFixed.cfg` (`FIX_LST = TRUE`) pass (76,710 states, 5-7 s). `LstRevert.cfg` and `Duplicate.cfg` still fail.
- Go test: passes with the fix.
- `make fv-check`: all configs give their expected result.

## Confidence

high for the revert (the model and the Go test agree, and the Go test calls the real `run` and `persistUpdate`). medium that this is the cause of the reports on production clusters: the report logs show the same step order (two runs, the later patch with the old value), but the model has no timing, so it does not say how often this happens. `CrashAfterCreate.cfg` shows a second way to get a duplicate (a restart between `Create` and the patch) that this fix does not close.
