# A pod cleanup that fails with a server error is dropped, and the pod of a completed workflow stays

- Issue: https://github.com/argoproj/argo-workflows/issues/17865 (found while checking #11588; no own issue)
- Still possible on main: yes (main at f0cea270d)

## Property

A finished pod of a completed workflow always has a cleanup that is queued or about to be queued (`NoLeakedPod` in `hack/fv/tla/podgc/PodGC.tla`).

## Cause

`processNextPodCleanupItem` retries a failed cleanup only when the error is transient or a conflict (`workflow/controller/pod/queue.go:259`). An HTTP 500 that is not in the list of transient errors (`util/errors/errors.go:40`), for example from an admission webhook, is logged ("failed to clean-up pod") and dropped. The workflow is completed and is not reconciled again, so nothing queues the cleanup again (see `11588-pod-gc-lost-after-restart.md`).

## Trace

Config `DeleteError.cfg`, invariant `NoLeakedPod`, 4 states.

| Step | Model action | Go code |
|---|---|---|
| 1 | `PodFinishes`, `Persist`, `QueuePods` | `operator.go:872`, `:926`, `pod/queue.go:112` |
| 2 | `RunCleanup` fails with a server error; `queue` becomes FALSE | `pod/queue.go:221-259` |
| 3 | The pod is finished, the workflow is completed, nothing is queued | `NoLeakedPod` fails |

## Go test

`TestFVCleanupRetriesServerError` in `workflow/controller/pod/fv_podgc_test.go`. Command: `go test -tags fv -run TestFVCleanupRetriesServerError ./workflow/controller/pod/`. On main it fails:

```text
Messages:   the delete failed with a server error and nothing retries it
```

## Proposed fix

Commit `8347084fa` on branch `fv/podgc-sync`: `retry = ... || apierr.IsInternalError(err)` at `pod/queue.go:259`. The workqueue rate limiter spaces the retries.

## Evidence for the fix

- Model: `DeleteErrorFixed.cfg` passes (14 states generated, 9 distinct). `DeleteError.cfg` still fails.
- Go test: passes with the fix.
- `make fv-check`: all configs give their expected result.

## Confidence

medium. The defect is real and the test confirms it. It is not known how often a server error happens at the delete in a real cluster. Other permanent errors (for example Forbidden) are still not retried, on purpose: a retry would not help.
