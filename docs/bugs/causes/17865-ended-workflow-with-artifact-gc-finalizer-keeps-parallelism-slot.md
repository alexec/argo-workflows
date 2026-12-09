# A workflow that ends with the artifact GC finalizer keeps its parallelism slot, so new workflows wait for ever.

- Issue: https://github.com/argoproj/argo-workflows/issues/17865 (new bug, found while checking #11808)
- Still possible on main: yes (main at f0cea270d)

## Property

An ended workflow does not hold a parallelism slot. In the model this is `EventuallyStarted` (a Pending workflow is eventually started). It fails in `hack/fv/tla/stuckrunning/GCSlot.cfg`.

## Cause

The throttler (`workflow/sync/multi_throttler.go`) gives a slot to a workflow when it is admitted (`queueThrottled`, line 204). The slot goes back only through `Remove`.

`processNextItem` calls `Remove` in a deferred function only when `!reconciliationNeeded(woc.wf)` (`workflow/controller/controller.go:1161`).
`reconciliationNeeded` (`controller.go:1280`) is also true for an ended workflow that still has the `FinalizerArtifactGC` finalizer.
With the strategy `OnWorkflowDeletion`, the finalizer stays until the workflow is deleted (`artifact_gc.go:674-680`).
The informer filter uses the same function, so it keeps the ended workflow and sends no Delete event (`controller.go:1432-1440`).
Thus nothing calls `Remove`, and the slot stays with the ended workflow until a user deletes it.
After `parallelism` such workflows, each new workflow is postponed with "Workflow processing has been postponed due to max parallelism limit" (`controller.go:1142`).
Because the postponed workflow is Pending, the postponement does not stop.

The informer Update handler also calls `throttler.Add` for the ended workflow (`controller.go:1464`), so it can take a slot again.

## Trace

| Step | Model action | Go code |
|---|---|---|
| 1 | `Create("b")` (Parallelism 1) | informer Add, `controller.go:1445`; `Add`+`queueThrottled`, `multi_throttler.go:117,204` |
| 2 | `Reconcile("b")`: Pending to Running | `processNextItem`, `controller.go:1105` |
| 3 | `Create("a")`: waits in `pending` | `multi_throttler.go:117` |
| 4 | `Reconcile("b")`: ends, finalizer kept, no `Remove` | deferred call, `controller.go:1161` |
| 5 | stutter: `a` is Pending for ever | `Admit` false, `controller.go:1142` |

## Go test

`TestFVEndedWorkflowWithArtifactGCFinalizerKeepsParallelismSlot` in `workflow/controller/fv_stuckrunning_test.go`.
Command: `go test -tags fv -run TestFVEndedWorkflowWithArtifactGC ./workflow/controller/`.
On main it fails: `my-wf-1 is postponed: the ended my-wf-0 still holds the only parallelism slot`.

## Proposed fix

In `controller.go`:

1. The deferred call removes the key when the workflow phase is completed, also if `reconciliationNeeded` is true.
2. A completed workflow is never postponed (as a Running workflow, #14123). Artifact GC must go on.
3. The informer Add and Update handlers do not call `throttler.Add` for a completed workflow (new method `addToThrottler`).

## Evidence for the fix

- Model: `GCSlotFixed.cfg` passes (65 states). `GCSlot.cfg` still fails.
- Go test: passes with the fix. `TestParallelism*`, `TestNamespaceParallelism*` and the artifact GC tests pass.
- `make fv-check`: see the final report.

## Confidence

high for the cause (Go test on the real code). The model has no priority order, no namespace limit, and no deadline for artifact GC.
Severity: Medium. It needs `artifactGC` with `OnWorkflowDeletion` and a `parallelism` limit. It stops every new workflow in the limit until the user deletes ended ones.
