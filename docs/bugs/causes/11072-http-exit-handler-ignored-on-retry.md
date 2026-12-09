# `argo retry` of a workflow with an HTTP exit handler ignored or stuck the exit handler

- Issue: https://github.com/argoproj/argo-workflows/issues/11072
- Still possible on main: no (not reproducible on main at f75d4576c; see the evidence, the commit that fixed it is not proven)

## Property

After `argo retry` (`workflow_server.go:495`) or `argo archive retry` (`archived_workflow_server.go:268`), no node of the old exit handler stays in the workflow, so the exit handler runs again.

## Cause

In v3.4.7, the logs of the issue show that the retried workflow runs "Running OnExit handler: exit-handler" without the line "HTTP node ... initialized Pending" for the exit node. The old exit node, an HTTP node (not a pod) in phase Failed, was kept by the retry. So the exit handler seemed ignored, and, with the archived workflow, the kept node was never run again by the agent.

On main, `FormulateRetryWorkflow` and `applyResetPlan` drop every node whose name starts with `<workflow>.onExit`, whatever its type (`workflow/util/util.go:1597`, from `497f33876` fix: correct retry logic, #13734, v3.7.0; later `2a3a7bfd2`). Both server paths call the same function.

I did not find another path. The agent TaskSet keeps no result of a finished node (`removeCompletedTaskSetStatus`, `workflow/controller/taskset.go:126`, called from `persistUpdates`, `operator.go:867`). If that patch fails it is only logged (a warning), and a stale result could then be applied to a node with the same ID after a retry (`taskset.go:240-247`). That is a possible but unconfirmed path, not modelled.

## Trace

No counterexample on main.

## Go test

`TestFormulateRetryWorkflowHTTPOnExit` in `workflow/util/retry_http_onexit_test.go` (no build tag; it passes on main).
It retries a Failed workflow whose HTTP template and HTTP exit handler both failed, and checks that no `.onExit` node is carried over and that the HTTP node is reset.
Command: `KUBECONFIG=/dev/null go test -run TestFormulateRetryWorkflowHTTPOnExit ./workflow/util/`

## Proposed fix

None.

## Evidence for the fix

- The Go test passes on main.
- MasonM could not reproduce on main in the issue comments (the exit handler ran again after `argo retry`).

## Confidence

medium. The test covers the retry formulation, not the agent pod or the TaskSet. I did not run an HTTP workflow in a cluster.
