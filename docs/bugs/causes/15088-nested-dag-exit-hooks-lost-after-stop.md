# After `argo stop`, a nested DAG ends while its child still waits for its exit hook, so the child and its exit hook never finish

- Issue: https://github.com/argoproj/argo-workflows/issues/15088
- Still possible on main: yes (main at f75d4576c; the Go test fails on it)

## Property

When a workflow ends, every task node has ended and every exit hook of it has run to the end (`CleanCompletion` in `hack/fv/tla/hooks/NestedHooks.tla`).
A node that has ended must not have a child that still runs (`NoOrphanedRunningNode`), because nothing enters that child again.

## Cause

Under a Stop shutdown, `Engine.finalize` ends the boundary as Failed when `exitHooksDone` is true (`workflow/controller/engine.go:692`, `isShutdown`).
`exitHooksDone` is true for a task whose node has not ended: `driveExitHook` returns `true` when `!node.Fulfilled()` (`workflow/controller/hook_handler.go:69`).
The check does not look at the task nodes. Thus a DAG boundary ends while its nested task (here `level2`) is still Running and waits for its own exit hooks.
After that, the ended boundary is not entered again, and `executeTask` returns at once for a fulfilled node (`workflow/controller/engine.go:811`).
So the nested DAG never ends and its exit hook is never created (`hook_handler.go:73`, needs a fulfilled task node).
The workflow then ends Failed with the `level2` node Running.

The same walk shows the first symptom of the issue: `level1.onExit` starts at the same time as `stopped-job.onExit`, because `level1` already ended.

## Trace

Workflow of the issue (DAG nested 3 levels, an exit hook on each task), `argo stop` while `stopped-job` runs.

| Step | Model action | Go code |
|---|---|---|
| 1 | `Stop` | `spec.shutdown = Stop`, `workflow/controller/operator.go:4469` |
| 2 | `PodKilled` | `applyExecutionControl` fails the running pod node, `workflow/controller/exec_control.go:49-58` |
| 3 | `Reconcile`, `Boundary(2)` | `Engine.Execute` of `level2`: task `stopped-job` ended, its hook is created (`hook_handler.go:73-92`), `exitHooksDone` false, `level2` stays Running (`engine.go:692`) |
| 4 | `Reconcile`, `Boundary(1)` | `Engine.Execute` of `level1`: task `level2` is not fulfilled, `driveExitHook` returns true (`hook_handler.go:69`), `finalize` ends `level1` Failed (`engine.go:692`) |
| 5 | `Reconcile`, `Boundary(0)` | root: task `level1` is fulfilled, its hook `level1.onExit` is created at the same time as `stopped-job.onExit` |
| 6 | later `Reconcile` | `level1` is fulfilled, so `executeTask` does not enter it (`engine.go:811`): `level2` stays Running, `level2.onExit` is never created |

TLC counterexample (`NestedHooks.cfg`, 4 states): `st = <<Failed, Running, Failed>>`, `hk = <<Running, none, Running>>`.

## Go test

`TestFVStopNestedDAGExitHooks` in `workflow/controller/fv_hooks_test.go`.
Command: `KUBECONFIG=/dev/null go test -tags fv -run TestFVStopNestedDAGExitHooks ./workflow/controller/`

On main it fails: `exit hook exithooks-bug-dag.level1.level2.onExit never ran; nodes: [exithooks-bug-dag.level1.level2=Running]`.
The final node table has `level1` Failed, `level1.onExit` Succeeded, `level2` Running, and the workflow Failed.

## Proposed fix

In `Engine.finalize`, do not use the Stop shortcut while a nested DAG or Steps task has not finished
(`workflow/controller/engine.go`, new `nestedBoundaryRunning`):

```diff
-	phase, message := e.assessDAGPhase(ctx, tasks, e.woc.GetShutdownStrategy().Enabled() && onExitCompleted && !e.onExitTemplate)
+	phase, message := e.assessDAGPhase(ctx, tasks, e.woc.GetShutdownStrategy().Enabled() && onExitCompleted && !e.onExitTemplate && !e.nestedBoundaryRunning(ctx, tasks))
```

A pod task does not hold the boundary. Thus "stop fails the steps boundary without waiting for its children"
(`TestPooledShutdownInterruptsClaimedTasks`, a pooled node that waits for its worker) still holds.
A first version of the fix used `e.running(ctx, tasks)`; it made that test fail, so it is not used.

## Evidence for the fix

- Model: `NestedHooksFixed.cfg` (`WAIT_FOR_NESTED_BOUNDARY = TRUE`) passes (9 states, under 1 s). `NestedHooks.cfg` (Go behavior) still fails `NoOrphanedRunningNode`. `NestedHooksFixedReach.cfg` shows that the workflow can finish with all hooks done.
- Go test: `TestFVStopNestedDAGExitHooks` passes with the fix.
- `make fv-check`: all configs give their expected result.

## Confidence

high for the cause (the Go test and the model give the same trace). medium for the fix: `go test ./workflow/controller/` passes except tests that need Docker; the model does not have Steps templates, Terminate, retries, or a hook that is itself nested.
