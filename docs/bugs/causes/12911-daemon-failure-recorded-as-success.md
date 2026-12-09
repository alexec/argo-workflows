# A daemon pod that failed on its own was recorded as Succeeded

- Issue: https://github.com/argoproj/argo-workflows/issues/12911
- Still possible on main: no (fixed by 91c99c140, `fix(controller): preserve NodeSucceeded on daemon pod PodFailed/PodSucceeded events after teardown`, #16396; main at f75d4576c)

## Property

A daemon whose pod fails while its boundary still runs must end its node Failed. Only the pod failure that the controller causes itself (teardown) is ignored.

## Cause

Before the fix, `assessNodeStatus` in the `PodFailed` case ignored every failure of a daemon pod, and set the node Succeeded (`workflow/controller/operator.go` at v3.5.5, the line that the issue links):

```go
case apiv1.PodFailed:
    // ignore pod failure for daemoned steps
    if tmpl != nil && tmpl.IsDaemon() { new.Phase = wfv1.NodeSucceeded }
```

The reason was the controller's own teardown: `killDaemonedChildren` stops the pod, and the pod then reports Failed (SIGTERM or SIGKILL gives a non-zero exit code). The code could not tell this failure from a failure of the daemon itself.

On main, `assessNodeStatus` uses `stoppedDaemon := tmpl.IsDaemon() && old.Succeeded()` (`workflow/controller/operator.go:1615`). `killDaemonedChildren` marks the node Succeeded in the same operation that queues the stop, before the controller sees the pod fail (`workflow/controller/exec_control.go:126-127`), so a Succeeded daemon node means "stopped by the controller".
Then `PodFailed` of a daemon that died on its own (node still Running and Daemoned) goes to `inferFailedReason` and the node is Failed (`operator.go:1650-1651`). A daemon pod that exits 0 on its own is also Failed (`operator.go:1634-1636`).

## Trace

No counterexample on main. The model of the fixed rule is not needed: the rule is a function of two values (`stoppedDaemon`, pod phase), and a unit test covers every case.

| Step | Case | Go code |
|---|---|---|
| 1 | daemon node Running+Daemoned, pod Failed | `operator.go:1643` falls to `inferFailedReason`, node Failed |
| 2 | daemon node Succeeded (stopped by the controller), pod Failed | `operator.go:1644-1650`, node stays Succeeded |

## Go test

Not a new test: `TestAssessNodeStatus` (`workflow/controller/operator_test.go:1487`, case "pod failed - daemoned, died on its own") and `TestDaemonTeardownEndToEnd` (`operator_test.go:1858`) pass on main.
Command: `KUBECONFIG=/dev/null go test -run 'TestAssessNodeStatus|TestDaemonTeardownEndToEnd' ./workflow/controller/`

## Proposed fix

None. Already on main.

## Evidence for the fix

- Go tests above pass on main.
- Not covered, and not a bug of this issue: a daemon that fails after the controller stopped it stays Succeeded by design (`operator.go:1644`).

## Confidence

high that the reported symptom (a daemon that fails on its own is Succeeded) is gone. I did not run it on a cluster; the evidence is the two unit tests and the code.
