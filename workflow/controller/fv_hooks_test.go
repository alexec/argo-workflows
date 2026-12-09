//go:build fv

// Reproductions for the hooks and daemons group (hack/fv/tla/hooks).
// Each test fails while its bug is not fixed. Run: go test -tags fv -run TestFV ./workflow/controller/
package controller

import (
	"testing"

	"github.com/stretchr/testify/require"
	apiv1 "k8s.io/api/core/v1"

	wfv1 "github.com/argoproj/argo-workflows/v4/pkg/apis/workflow/v1alpha1"
	"github.com/argoproj/argo-workflows/v4/util/logging"
	"github.com/argoproj/argo-workflows/v4/workflow/validate"
)

const fvNestedExitHooks = `
apiVersion: argoproj.io/v1alpha1
kind: Workflow
metadata:
  name: exithooks-bug-dag
  namespace: default
spec:
  entrypoint: level0
  templates:
  - name: level0
    dag:
      tasks:
      - name: level1
        template: level1
        hooks:
          exit:
            template: job
  - name: level1
    dag:
      tasks:
      - name: level2
        template: level2
        hooks:
          exit:
            template: job
  - name: level2
    dag:
      tasks:
      - name: stopped-job
        template: job
        hooks:
          exit:
            template: job
  - name: job
    container:
      image: busybox
      command: [sleep, "10"]
`

// #15088: `argo stop` while the innermost job runs. Every exit hook must run, inner first, and the
// workflow must finish.
func TestFVStopNestedDAGExitHooks(t *testing.T) {
	ctx := logging.TestContext(t.Context())
	wf := wfv1.MustUnmarshalWorkflow(fvNestedExitHooks)
	cancel, controller := newController(ctx, wf)
	defer cancel()
	require.NoError(t, validate.Workflow(ctx, nil, nil, wf.DeepCopy(), nil, validate.Opts{}))
	woc := newWorkflowOperationCtx(ctx, wf, controller)
	woc.operate(ctx)
	makePodsPhase(ctx, woc, apiv1.PodRunning)
	woc = newWorkflowOperationCtx(ctx, woc.wf, controller)
	woc.operate(ctx)

	woc.wf.Spec.Shutdown = wfv1.ShutdownStrategyStop
	// the running job is interrupted; hook pods then run to completion
	r4C29KillActivePods(ctx, t, woc)
	seen := map[string]bool{}
	for range 40 {
		woc = newWorkflowOperationCtx(ctx, woc.wf, controller)
		woc.operate(ctx)
		for _, n := range woc.wf.Status.Nodes {
			if !n.Fulfilled() && len(n.Name) > 6 && n.Name[len(n.Name)-6:] == ".onExit" {
				seen[n.Name] = true
			}
		}
		r4SetPodsPhase(t, ctx, woc, apiv1.PodSucceeded, func(pod *apiv1.Pod) bool {
			return pod.Status.Phase != apiv1.PodSucceeded && pod.Status.Phase != apiv1.PodFailed
		})
	}
	t.Logf("hooks seen running: %v", seen)
	for _, n := range woc.wf.Status.Nodes {
		t.Logf("NODE %s type=%s phase=%s boundary=%s msg=%q children=%v", n.Name, n.Type, n.Phase, n.BoundaryID, n.Message, n.Children)
	}
	t.Logf("workflow phase %s", woc.wf.Status.Phase)
	for _, name := range []string{
		"exithooks-bug-dag.level1.level2.stopped-job.onExit",
		"exithooks-bug-dag.level1.level2.onExit",
		"exithooks-bug-dag.level1.onExit",
	} {
		n, err := woc.wf.GetNodeByName(name)
		require.NoError(t, err, "exit hook %s never ran; nodes: %v", name, r4Unfulfilled(woc))
		require.True(t, n.Fulfilled(), "hook %s not finished", name)
	}
	require.True(t, woc.wf.Status.Phase.Completed(), "workflow stuck; unfulfilled: %v", r4Unfulfilled(woc))
}
