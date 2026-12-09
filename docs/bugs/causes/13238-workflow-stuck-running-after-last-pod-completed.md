# The node of the last step stays Pending, and the workflow Running, although its pod is Completed.

- Issue: https://github.com/argoproj/argo-workflows/issues/13238
- Still possible on main: unknown (main at f0cea270d). The most likely cause in the report is not in main any more.

## Property

A node whose pod has ended is fulfilled after the pod is seen (`EventuallyFulfilled` in `hack/fv/tla/taskresult/`). No new model.

## Cause

Not found. The report has no workflow and no version. What it shows:

- The executor log has `failed to patch task set, falling back to legacy/insecure pod patch ... workflowtaskresults.argoproj.io is forbidden`. The workflow RBAC was wrong, and the executor used the pod-patch fallback to save its outputs. The fallback is not in main: `grep "falling back to legacy"` finds nothing, and the maintainer says it goes in 3.6 (#13100). On main an executor with no RBAC fails its pod, and the node ends with the error.
- The reporter says the log shows "postponed due to max parallelism limit" and `parallelism` is 6000 in the ConfigMap, with 1 700 workflows Running. That is far below the limit, so the slots may have leaked (see `17865-ended-workflow-with-artifact-gc-finalizer-keeps-parallelism-slot.md` for one way). On main a Running workflow is never postponed (see `11808-running-workflow-postponed-by-max-parallelism.md`), so this does not stop a Running workflow now.
- The 1 700 running workflows with a rate limit on events (`Server rejected event`) show a loaded controller. Two candidates are the same as in `15034-step-group-stays-running-after-child-succeeded.md`: operations that stop at their deadline, and a pod informer that is behind.
- The two known task-result bugs (`hack/fv/tla/taskresult/`) do not explain it: they need a resource pod or a result with the same node ID.

## Trace

None.

## Go test

None.

## Proposed fix

None.

## Evidence for the fix

None.

## Confidence

low. Close as "cannot reproduce on main" unless a new report has the Workflow status, the controller log of the operations, and the version (4.x).
Severity: Medium (it stops a workflow), but with no repro.
