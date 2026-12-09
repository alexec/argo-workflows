# TLA+ model of pod GC (#11588)

`PodGC.tla` models the pod cleanup of `workflow/controller/pod` with the strategy `OnPodCompletion`: the in-memory cleanup queue, the reconcile that fills it after the workflow update, pod informer events, and a restart of the controller. One workflow, one pod. The Go mapping is in the header of the spec.

Run all: `make fv-check`. Run one: `make fv-tlc SPEC=hack/fv/tla/podgc/PodGC.tla CFG=hack/fv/tla/podgc/Restart.cfg`.

| Config | Constants | Result |
|---|---|---|
| Baseline | no restart, no delete error | pass (12 states) |
| Restart | restart on; Go behavior | **NoLeakedPod fails** (20 states) |
| RestartFixed | restart on; `commonPodEvent` queues a finished pod of a completed workflow | pass (33 states) |
| DeleteError | delete can fail with a server error; Go behavior | **NoLeakedPod fails** (13 states) |
| DeleteErrorFixed | same; a server error is retried | pass (14 states) |
| AllFixed | restart and delete errors, both fixes | pass (37 states) |

Bugs (causes in `docs/bugs/causes/`): `11588-pod-gc-lost-after-restart.md`, `17865-pod-cleanup-dropped-on-server-error.md`, `17865-orphaned-pod-not-deleted-for-on-completion-strategies.md` (no model: one statement).

Not modelled: the delay (`deleteDelayDuration`), a lost write of the workflow status (the pod's node is missing from the persisted status; the cleanup skips such a pod, `pod_cleanup.go:38-43`), several pods, leader change, the finalizer.

Go tests: `workflow/controller/pod/fv_podgc_test.go`, `go test -tags fv -run TestFV ./workflow/controller/pod/`.
