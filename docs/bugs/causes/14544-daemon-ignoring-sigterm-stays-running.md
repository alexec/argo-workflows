# A daemon pod whose process ignores SIGTERM stays Running after the workflow ended

- Issue: https://github.com/argoproj/argo-workflows/issues/14544
- Still possible on main: yes, partly (main at f75d4576c). The controller sends SIGTERM and then SIGKILL, but SIGKILL to PID 1 has no effect, and the delayed SIGKILL is lost when the controller restarts.

## Property

When the controller has nothing left to do for a stopped daemon, its pod is gone (`NoZombieDaemon` in `hack/fv/tla/hooks/DaemonKill.tla`).

## Cause

1. `killDaemonedChildren` marks the daemon node Succeeded and clears `Daemoned` (`workflow/controller/exec_control.go:126-128`). It queues `terminateContainers`. From then on nothing looks at the daemon again (`hasDaemonNodes`, `workflow/controller/operator.go:2847`).
2. `terminateContainers` sends SIGTERM to PID 1 of each running container, and queues `killContainers` after `terminationGracePeriodSeconds` (30 s by default) (`workflow/controller/pod/queue.go:203-211`, `signalContainers`, `queue.go:57-74`).
3. `killContainers` sends SIGKILL in the same way (`queue.go:212-215`). The signal is an exec in the container: `kill -9 1`, or `argoexec kill 9 1` (`workflow/signal/signal.go:39-80`, `cmd/argoexec/commands/kill.go`).
   The process that runs the command is in the PID namespace of the container, and PID 1 is the init process of that namespace. The kernel does not deliver SIGKILL (or SIGSTOP) to the init process from a process in the same namespace (`pid_namespaces(7)`). So a daemon that ignores SIGTERM is not killed. Nothing deletes the pod: the pod stays Running, and no node or log shows an error.
4. The delayed `killContainers` entry is only in the in-memory work queue (`queuePodForCleanupAfter`, `queue.go:274`). If the controller restarts or loses the lease between the SIGTERM and the SIGKILL, the entry is lost, and no later code sends it (the node is already Succeeded, see 1).

Pod garbage collection (`podGC`) can delete the pod after the workflow ended. The default strategy does not.

## Trace

| Step | Model action | Go code |
|---|---|---|
| 1 | `BoundaryEnds` | `exec_control.go:126-128` (`TerminateContainers`, node Succeeded) |
| 2 | `SigTerm` (daemon ignores it, `killContainers` queued) | `pod/queue.go:203-211` |
| 3 | `SigKill` (no effect on PID 1; `pod` stays Running) | `pod/queue.go:212-215`, `signal/signal.go:39-80` |

`DaemonKill.cfg` has this trace (4 states). `DaemonKillRestart.cfg` has a second trace: `Restart` after step 2 loses the queued SIGKILL.

## Go test

`TestFVDaemonIgnoringSigtermIsDeleted` in `workflow/controller/pod/fv_daemon_kill_test.go`.
Command: `KUBECONFIG=/dev/null go test -tags fv -run TestFVDaemonIgnoringSigtermIsDeleted ./workflow/controller/pod/`
On main it fails: `after SIGKILL to PID 1 (a no-op from inside the PID namespace) the pod must be deleted through the API server`.
The test runs the real pod cleanup queue (SIGTERM step, SIGKILL step) against a fake clientset. It cannot show that the kernel drops the signal: that part is the claim of step 3, from `pid_namespaces(7)`, and was not run on a cluster here.

## Proposed fix

After the SIGKILL step, delete the pod through the API server. The kubelet then kills the container, whatever the process does:

```diff
 		case killContainers:
 			if _, err := c.signalContainers(ctx, namespace, podName, syscall.SIGKILL); err != nil {
 				return err
 			}
+			c.queuePodForCleanup(ctx, namespace, podName, deletePod)
```

This does not fix cause 4 (a restart between the signals). That needs a new rule that is out of scope for a minimal fix: for example, on start, send `terminateContainers` to every Running pod of a completed workflow that has a daemon node.

## Evidence for the fix

- Model: `DaemonKillFixed.cfg` passes (4 states). `DaemonKill.cfg` (Go behavior) fails `NoZombieDaemon`. `DaemonKillRestart.cfg` (fix on, restart on) still fails: the restart path is not fixed.
- Go test: passes with the fix.
- `make fv-check`: all configs give their expected result.

## Confidence

medium. The queue behavior is shown by the Go test. The kernel rule for SIGKILL to PID 1 is from the man page and I did not run it on a cluster; the issue also says the daemon "catches SIGTERM", which fits. The model has no podGC, no `terminationGracePeriodSeconds` of 0, and no failure of the exec call itself (it is ignored in `signalContainers`).
