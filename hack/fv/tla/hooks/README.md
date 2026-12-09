# TLA+ models of daemons, exit handlers and hooks

Models of the stop of nested exit hooks and of daemon pod teardown (argo-workflows `main`, f75d4576c). One reconcile is one step.

Run all models: `make fv-check`. Run one: `make fv-tlc SPEC=hack/fv/tla/hooks/NestedHooks.tla CFG=hack/fv/tla/hooks/NestedHooks.cfg`.

## Models

| Spec | What it models |
|---|---|
| `NestedHooks.tla` | Three nested tasks (two DAGs and a pod), each with an exit hook, and `argo stop`: `Engine.Execute`, `processHooks`, `driveExitHook`, `finalize` (#15088). |
| `DaemonKill.tla` | A daemon pod that ignores SIGTERM: `killDaemonedChildren`, the pod cleanup queue (SIGTERM, delayed SIGKILL), a controller restart (#14544). |

## Results

| Spec / config | Property | Result |
|---|---|---|
| NestedHooks / NestedHooks | TypeOK, NoOrphanedRunningNode, CleanCompletion | **NoOrphanedRunningNode fails** (4 states) |
| NestedHooks / NestedHooksFixed | same | pass (9 states) |
| NestedHooks / NestedHooksFixedReach | NeverCompletes | fails, as expected: the workflow can finish with all hooks done (9 states) |
| DaemonKill / DaemonKill | TypeOK, NoZombieDaemon | **NoZombieDaemon fails** (4 states) |
| DaemonKill / DaemonKillFixed | same | pass (4 states) |
| DaemonKill / DaemonKillRestart | same, fix on, restart on | **NoZombieDaemon fails** (5 states): the lost delayed SIGKILL is not fixed |

## Go tests

`workflow/controller/fv_hooks_test.go` and `workflow/controller/pod/fv_daemon_kill_test.go`, with the build tag `fv`.
The causes are in `docs/bugs/causes/`.

## Not modelled

Steps templates, Terminate, retry nodes, hooks that are nested templates, podGC, the real kernel behavior of SIGKILL to PID 1 (taken from `pid_namespaces(7)`).
Issues #12911 (fixed on main) and #11072 (not reproducible on main) have no model: see their cause files.
