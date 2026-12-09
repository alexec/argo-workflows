# A Running workflow that lost its throttler slot is postponed for ever ("postponed due to max parallelism limit").

- Issue: https://github.com/argoproj/argo-workflows/issues/11808
- Still possible on main: no (fixed on main by a862e823b, "fix(controller): do not postpone already-Running workflows. Fixes #14123 (#16569)"; main at f0cea270d)

## Property

A Running workflow is eventually reconciled to its end. In the model this is `EventuallyDone`. It fails in `hack/fv/tla/stuckrunning/ThrottlerOld.cfg` (`RUNNING_BYPASS = FALSE`) and passes in `Throttler.cfg` (`RUNNING_BYPASS = TRUE`, the code on main).

## Cause

Before the fix, `processNextItem` postponed each workflow that `throttler.Admit(key)` did not admit, also a Running one.
A Running workflow can lose its entry in the throttler: `Remove` is called at the end of an operation when the workflow looks completed in memory but the write failed (the archive path), or at a restart race.
The workflow is then in neither `running` nor `pending` (`multi_throttler.go`). `Add` is called only by informer events, and `queueThrottled` takes keys only from `pending`.
Thus `Admit` is false for ever, and the workflow (here the onExit pod) is never reconciled. The log has only the postpone message, as in the report (20 hours).

On main, `controller.go:1142` does not postpone a workflow in phase Running.

## Trace

| Step | Model action | Go code |
|---|---|---|
| 1 | `Create("b")`, `Reconcile("b")` | `controller.go:1445`, `processNextItem` |
| 2 | `Reconcile("a")` runs while `b` ends | `controller.go:1105` |
| 3 | `Drop("a")` | `Remove`, `multi_throttler.go:149` (deferred call `controller.go:1161`) |
| 4 | `Reconcile("a")`: not admitted, Running, postponed | `controller.go:1142` (old condition without `Phase != Running`) |
| 5 | `Update("a")`, `Drop("a")` repeat | informer Update, `controller.go:1464` |

## Go test

`TestParallelismDoesNotPostponeRunningWorkflows` (`workflow/controller/controller_test.go:712`) already tests main. It passes. No new `fv` test.

## Proposed fix

None needed: it is in main (a862e823b).

## Evidence for the fix

- Model: `Throttler.cfg` passes (117 states). `ThrottlerOld.cfg` fails `EventuallyDone`.

## Confidence

medium. The report has no workflow and no archive setting, so the exact way the slot was lost (v3.4.11) is not known. Other causes of a lost slot are in the model as `Drop`. The new bug in `17865-ended-workflow-with-artifact-gc-finalizer-keeps-parallelism-slot.md` gives the same message for new workflows.
