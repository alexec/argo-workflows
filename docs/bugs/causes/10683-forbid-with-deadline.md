# Forbid with activeDeadlineSeconds: the cron controller does not keep a workflow that exceeded its deadline in the active list

- Issue: https://github.com/argoproj/argo-workflows/issues/10683
- Still possible on main: unknown (main at f75d4576c). The model finds no cause in the cron controller. The report is a request for a new policy and has no workflow, no log and no version after v3.3.10.

## Property

Forbid never has two active workflows (`ForbidAtMostOneActive`), and a finished workflow leaves `status.active` (the model removes it in `SyncAll` after `WfDone`).

## Cause

No cause found in `workflow/cron`.

A workflow that passes `activeDeadlineSeconds` is marked `Failed` with the message `Deadline exceeded` by the workflow controller (`workflow/controller/operator.go:1078`, `operator.go:1151`). The cron controller treats a workflow as finished when `Status.Fulfilled()` is true, and this is `Phase.Completed()` (`pkg/apis/workflow/v1alpha1/workflow_types.go:2718`). `Failed` is completed, so `reconcileActiveWfs` removes the workflow from `status.active` (`operator.go:405-420`) in at most one `CRON_SYNC_PERIOD` (10 s). Forbid then lets the next schedule run, and a slot that was skipped runs from `shouldOutstandingWorkflowsBeRun` if it is inside `startingDeadlineSeconds`. The request for a `ForbidIgnoreDeadline` policy is not needed for this case.

The report ("the pod stays with DeadlineExceeded") fits a workflow that is not marked completed: for example, a workflow whose pods or exit handlers do not end, or a workflow controller that is down. Then Forbid blocks, which is the documented behavior. That is outside `workflow/cron`.

One cron-side way to block Forbid stays: `syncCronWorkflow` returns at the first error of `enforceHistoryLimit` (`controller.go:301-312`) before `reconcileActiveWfs`. If a delete fails for a long time (for example, an admission webhook that rejects deletes), the active list is never cleaned and Forbid blocks. The model does not have this, and no Go test confirms it.

The same cause as #14071 or #14022 does not explain this report: those two start more workflows than allowed (a second run), and this report has too few.

## Trace

No trace. `Forbid` configs (`RestartForbidFixed.cfg`, `DuplicateFixed.cfg`) have workflows that finish by `WfDone`, which models both a normal end and a deadline.

## Go test

None. No Go test fails on main for this report.

## Proposed fix

None. Ask the reporter for the workflow phase and `status.active` when it blocks.

## Evidence for the fix

None.

## Confidence

low for "not a cron bug". The report has not enough data. Verified: a Failed workflow leaves the active list (code read, not run in a cluster).
