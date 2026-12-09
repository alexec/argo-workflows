# TLA+ model of workflow/cron

Model of the CronWorkflow controller in `workflow/cron` (argo-workflows `main`, f75d4576c): the cron trigger (`Run`), the work queue (`processNextCronItem`, `runOutstandingWorkflows`), `syncAll`, the two informer caches, the patch of the status, workflow completion and deletion, and controller restart or loss of the lease.

Run all models: `make fv-check`. Run one: `make fv-tlc SPEC=hack/fv/tla/cron/CronWf.tla CFG=hack/fv/tla/cron/LstRevert.cfg`. The first lines of each config give its spec and its expected result.

## Model

| Part | Go code |
|---|---|
| `Fire` (cron job `Run`, no lock) | `workflow/cron/operator.go:80`, `cron_facade.go:51` |
| `Process` (queue worker, `keyLock`) | `workflow/cron/controller.go:125-200` |
| `RunStep` (policy, terminate, Create) | `operator.go:90-150`, `operator.go:290-330` |
| `Patch` (`persistUpdate`) | `operator.go:197-215` |
| `SyncAll` (`reconcileActiveWfs`) | `controller.go:215-270`, `operator.go:407-445` |
| `DeliverCron`, `DeliverWf` | informers, `controller.go:100-110`, `controller.go:176-200` |
| `Restart` | `cmd/workflow-controller/main.go:185` (a lost lease stops the controller and the cron controller) |

Assumptions: a reconcile and an API call are short and a schedule slot is long, so the clock moves on only when the operations and the informers have caught up (`Quiet`). A workflow does not finish while a patch that records it is in flight. The workflow informer is allowed to lag and to be unsynced after a restart. A second controller that runs at the same time as the first (a lease that has expired but is still used) is not modeled.

## Constants

`POLICY`, `DEADLINE` (startingDeadlineSeconds, in slots), `GC` (workflows are deleted after they finish), `MAX_RESTARTS`, `RESTART_MID_OP`, and the fixes `FIX_LST`, `FIX_OWN`, `FIX_WAIT_SYNC`.

## Results

| Config | Property | Result |
|---|---|---|
| LstRevert | LSTNeverReverts | **fails** (1,155 states) |
| LstRevertFixed (`FIX_LST`) | LSTNeverReverts | pass (76,710 states) |
| Duplicate | OnePerSchedule | **fails** (7,092 states) |
| DuplicateFixed (`FIX_LST`) | OnePerSchedule | pass (76,710 states) |
| ReplaceSelf | NoSelfTerminate | **fails** (357 states) |
| ReplaceSelfFixed (`FIX_OWN`) | NoSelfTerminate | pass (2,212 states) |
| RestartForbid | ForbidAtMostOneActive | **fails** (836 states) |
| RestartForbidFixed (`FIX_WAIT_SYNC`, restart in the middle of a run) | ForbidAtMostOneActive | pass (22,111 states) |
| CrashAfterCreate (no fix) | OnePerSchedule | **fails** (6,656 states) |

## Causes (files in `docs/bugs/causes/`)

1. `14071-stale-run-reverts-last-scheduled-time.md`: a run that starts from an old copy of the CronWorkflow patches the old `lastScheduledTime` back. The finished run is a missed run again and a second workflow starts.
2. `14022-replace-stops-own-workflow.md`: `syncAll` puts the workflow of slot T in `status.active` before the run records T. The queue worker then runs T again, and Replace stops the workflow of T.
3. `17865-syncall-empties-active-before-workflow-informer-syncs.md`: after a restart, `syncAll` lists no workflow and removes every entry of `status.active`, so Forbid starts a second workflow.
4. `10683-forbid-with-deadline.md`: not caused by the cron controller as far as the model shows.

## Not fixed

`CrashAfterCreate`: the controller stops between `Create` and the status patch. The slot is not recorded. If the workflow is finished and deleted before the next controller starts, the slot is a missed run again and runs a second time. The name of a workflow comes from the schedule time, so this only happens when the workflow is deleted inside `startingDeadlineSeconds` (a short `ttlStrategy` or history limit). A fix needs a record that outlives the workflow, which is a larger change.
