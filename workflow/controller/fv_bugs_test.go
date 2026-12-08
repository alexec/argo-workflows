//go:build fv

// Reproductions of the TaskResult.tla counterexamples (hack/fv/tla/taskresult).
// Each test fails while its bug is not fixed. Run: go test -tags fv -run TestFV ./workflow/controller/
package controller

import (
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	apiv1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	"github.com/argoproj/argo-workflows/v4/pkg/apis/workflow"
	wfv1 "github.com/argoproj/argo-workflows/v4/pkg/apis/workflow/v1alpha1"
	"github.com/argoproj/argo-workflows/v4/util/logging"
	"github.com/argoproj/argo-workflows/v4/workflow/common"
)

const fvScriptResult = `
apiVersion: argoproj.io/v1alpha1
kind: Workflow
metadata:
  name: fv-stale
  namespace: default
spec:
  entrypoint: main
  templates:
  - name: main
    steps:
    - - name: gen
        template: gen
    - - name: use
        template: use
        arguments:
          parameters:
          - name: x
            value: "{{steps.gen.outputs.result}}"
  - name: gen
    script:
      image: alpine
      command: [sh]
      source: echo hi
  - name: use
    inputs:
      parameters:
      - name: x
    container:
      image: alpine
      command: [echo, "{{inputs.parameters.x}}"]
`

const fvResource = `
apiVersion: argoproj.io/v1alpha1
kind: Workflow
metadata:
  name: fv-resource
  namespace: default
spec:
  entrypoint: main
  templates:
  - name: main
    resource:
      action: create
      manifest: |
        apiVersion: v1
        kind: ConfigMap
        metadata:
          generateName: x-
`

// TaskResult.tla, config ResourceCrash: a resource pod's main (argoexec resource) writes the
// placeholder, then is OOM-killed. No aux container, not evicted.
func TestFVResourcePodKilledAfterPlaceholder(t *testing.T) {
	t.Setenv("RECENTLY_STARTED_POD_DURATION", "0s")
	t.Setenv("RECENTLY_DELETED_POD_DURATION", "0s")
	t.Setenv("TASK_RESULT_TIMEOUT_DURATION", "0s")
	ctx := logging.TestContext(t.Context())
	wf := wfv1.MustUnmarshalWorkflow(fvResource)
	cancel, controller := newController(ctx, wf)
	defer cancel()

	woc := r4Operate(t, ctx, controller, wf)
	pods, err := listPods(ctx, woc)
	require.NoError(t, err)
	require.Len(t, pods.Items, 1)
	for _, c := range pods.Items[0].Spec.Containers {
		t.Logf("container %s", c.Name)
	}
	makePodsPhase(ctx, woc, apiv1.PodRunning, r4IncompleteTaskResult(ctx, t))
	woc = r4Operate(t, ctx, controller, woc.wf)
	makePodsPhase(ctx, woc, apiv1.PodFailed, withExitCode(137))
	for range 5 {
		woc = r4Operate(t, ctx, controller, woc.wf)
	}
	n := woc.wf.Status.Nodes[woc.wf.Name]
	t.Logf("node phase=%s synced=%v fulfilled=%v; workflow phase=%s", n.Phase, *n.TaskResultSynced, n.Fulfilled(), woc.wf.Status.Phase)
	assert.True(t, woc.wf.Status.Phase.Completed(), "workflow must complete after TASK_RESULT_TIMEOUT_DURATION, got %s", woc.wf.Status.Phase)
}

// TaskResult.tla, config Stale: a result with gen's node ID is left from a deleted workflow of the
// same name (owner GC not done). It carries label true and old outputs.
func TestFVStaleResultFromSameNameWorkflow(t *testing.T) {
	ctx := logging.TestContext(t.Context())
	wf := wfv1.MustUnmarshalWorkflow(fvScriptResult)
	cancel, controller := newController(ctx, wf)
	defer cancel()

	genID := wf.NodeID("fv-stale[0].gen")
	old := "old-run"
	stale := &wfv1.WorkflowTaskResult{
		TypeMeta: metav1.TypeMeta{APIVersion: workflow.APIVersion, Kind: workflow.WorkflowTaskResultKind},
		ObjectMeta: metav1.ObjectMeta{
			Name: genID,
			Labels: map[string]string{
				common.LabelKeyWorkflow:               wf.Name,
				common.LabelKeyReportOutputsCompleted: "true",
			},
			OwnerReferences: []metav1.OwnerReference{common.WorkflowOwnerReference(wf.Name, "uid-of-deleted-workflow")},
		},
		NodeResult: wfv1.NodeResult{Outputs: &wfv1.Outputs{Result: &old}},
	}
	created, err := controller.wfclientset.ArgoprojV1alpha1().WorkflowTaskResults("default").Create(ctx, stale, metav1.CreateOptions{})
	require.NoError(t, err)
	waitForInformer(ctx, controller.taskResultInformer, created, func(any) bool { return true })

	woc := r4Operate(t, ctx, controller, wf)
	makePodsPhase(ctx, woc, apiv1.PodRunning)
	woc = r4Operate(t, ctx, controller, woc.wf)
	gen := woc.wf.Status.Nodes.FindByDisplayName("gen")
	require.NotNil(t, gen)
	t.Logf("gen while running: phase=%s outputs=%+v", gen.Phase, gen.Outputs)
	makePodsPhase(ctx, woc, apiv1.PodSucceeded, withExitCode(0))
	woc = r4Operate(t, ctx, controller, woc.wf)
	woc = r4Operate(t, ctx, controller, woc.wf)
	dumpNodes(t, "after gen Succeeded", woc.wf)
	gen = woc.wf.Status.Nodes.FindByDisplayName("gen")
	if gen.Outputs != nil && gen.Outputs.Result != nil {
		t.Logf("gen result=%q", *gen.Outputs.Result)
	}
	pods, err := listPods(ctx, woc)
	require.NoError(t, err)
	for _, p := range pods.Items {
		for _, c := range p.Spec.Containers {
			if c.Name == common.MainContainerName {
				t.Logf("pod %s main cmd=%v args=%v", p.Name, c.Command, c.Args)
			}
		}
	}
	assert.False(t, gen.Outputs != nil && gen.Outputs.Result != nil && *gen.Outputs.Result == old, "gen took the deleted workflow's result")
}
