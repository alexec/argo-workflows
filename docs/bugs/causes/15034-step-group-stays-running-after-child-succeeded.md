# A StepGroup stays Running although its only child pod Succeeded, and the workflow does not go on.

- Issue: https://github.com/argoproj/argo-workflows/issues/15034
- Still possible on main: unknown (main at f0cea270d). Main has no known path that leaves the StepGroup Running when an operation reaches it.

## Property

A Steps group whose steps are all finished is Succeeded after the next operation that reaches it. There is no TLA+ model for this issue (see "Confidence").

## Cause

Not found. What the code shows:

- On main, the group phase is derived again at each operation (`Engine.assessStepGroup`, `workflow/controller/engine.go:361`) from the step nodes, and written with `markNodePhase`. No state in memory is needed. A lost update is repaired by the next operation that reaches the group. The reporter's status has the child `Succeeded` with its outputs, and the group `Running` with `progress: 1/1`: that is the state before the group is assessed.
- The task-result hold cannot explain it. The reporter's child node has no `taskResultSynced` field, and `Fulfilled(nil)` is true. The two known bugs in `hack/fv/tla/taskresult/` (a timeout that does not fire, a stale result with the same node ID) hold a node in `Failed` or `Succeeded` with `taskResultSynced=false`, not a Succeeded node with no flag.
- The log in the report has `Deadline exceeded` warnings. An operation stops when it passes `MAX_OPERATION_TIME` (30 s): `checkConstraints` returns `ErrDeadlineExceeded` for each node that is not fulfilled before its template is run (`operator.go:2511`, `operator_template_execution.go:56`). Each operation starts again at the entry node and visits the tree in the same order. If the time to reach this StepGroup, in a very large nested workflow, is more than the limit on every operation, the group is never reached, and a restart of the controller does not change it. The report fits this: it happens "under high load", `argo stop` and a restart do not help. This is a hypothesis. The report has no timing, and the three warnings in the log do not show that every operation stops early.
- Another candidate: the update of a very large status fails in every operation, so progress is never saved. The report has no such log line.

A second reporter (v4.0.6, `latteye`) has a different case: the node is Pending and the pod is Succeeded. The log shows "Workflow pod is missing" for a pod created 10 s before, then "Failed pod creation: already exists", then no more operations. For a Pending node whose pod is not in the informer, `podReconciliation` skips the node (`operator.go:1395`) and the template code creates the pod again. `createPodFromBuild` (`workflowpod_submit.go:140-152`) gets the existing pod from the API and returns it, but nothing reads its phase. The node moves on only when the pod informer gives the pod. If the pod informer never has the pod, each operation does the same, and the node stays Pending. This needs a pod informer that does not give the pod; no reason for that was found.

## Trace

No trace is confirmed.

## Go test

None. A test with `maxOperationTime` of 0 shows only that an operation that is out of time at the entry node does nothing; it does not show a starvation with real timings.

## Proposed fix

None. If the deadline hypothesis is true, an operation must make progress even at its deadline. For example, a Steps or DAG node that already exists would be assessed when its children are fulfilled, and only the start of new work would stop at the deadline. This is not tested and changes the meaning of `MAX_OPERATION_TIME`.

## Evidence for the fix

None.

## Confidence

low. To go on, we need the full `status.nodes`, the controller log for the workflow (all operations, with times), and the number of nodes in the status. `bart-rozycki` could not reproduce it on 3.7.2 either.
Severity: High if it happens (the workflow cannot end, and no user action helps), but it has no known cause and no repro.
