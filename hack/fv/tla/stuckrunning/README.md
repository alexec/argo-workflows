# TLA+ models: workflows that stay Running (parallelism throttler and Steps with a daemon)

TLC 2026-12-09, one worker, `nice -n 19`, each config under 1 s. Spec file, config, result:

| Spec | Config | Constants that differ | Result | States (generated / distinct) |
|---|---|---|---|---|
| `Throttler.tla` | `Throttler` | Go behaviour on main: Running workflows are never postponed, a slot can be dropped | no error | 117 / 33 |
| | `ThrottlerOld` | no Running bypass (before #16569, issue 11808) | `EventuallyDone` violated | 145 / 48 |
| | `GCSlot` | an ended workflow can keep the artifact GC finalizer | `EventuallyStarted` violated | 57 / 28 |
| | `GCSlotFixed` | `processNextItem` removes an ended workflow whatever its finalizers | no error | 65 / 29 |
| `StepsDaemon.tla` | `StepsDaemon` | the Steps template fails at the retry limit of the daemon while a later group runs | `NoRunningNodeInEndedWorkflow` violated | 44 / 20 |
| | `StepsDaemonFixed` (option A in the cause file) | the template fails when no group runs | no error | 54 / 22 |

Go tests (build tag `fv`, `workflow/controller/fv_stuckrunning_test.go`):

- `TestFVEndedWorkflowWithArtifactGCFinalizerKeepsParallelismSlot` (`GCSlot`)
- `TestFVWorkflowEndsWhileStepAfterDaemonRuns` (`StepsDaemon`)
- `TestFVDeletedDaemonPodIsRetried` (second effect of issue 14878, no model, no fix)

Not modelled: the priority order and the namespace limit of the throttler, the 20 minute resync, the operation deadline, task results (see `hack/fv/tla/taskresult/`).
