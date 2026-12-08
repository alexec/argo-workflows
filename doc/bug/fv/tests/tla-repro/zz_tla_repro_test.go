//go:build tlarepro

// Throwaway reproductions of TLA+ counterexamples (~/argo-fv/taskresult). Not for commit.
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
	"github.com/argoproj/argo-workflows/v4/workflow/validate"
)

const tlaScriptResult = `
apiVersion: argoproj.io/v1alpha1
kind: Workflow
metadata:
  name: tla-race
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

// Race: the pod informer shows gen Succeeded before the task-result informer
// has any result for gen (neither placeholder nor final).
func TestTLA_PodEventBeforeTaskResult(t *testing.T) {
	ctx := logging.TestContext(t.Context())
	wf := wfv1.MustUnmarshalWorkflow(tlaScriptResult)
	require.NoError(t, validate.Workflow(ctx, nil, nil, wf.DeepCopy(), nil, validate.Opts{}))
	cancel, controller := newController(ctx, wf)
	defer cancel()

	woc := r4Operate(t, ctx, controller, wf)
	makePodsPhase(ctx, woc, apiv1.PodRunning)
	woc = r4Operate(t, ctx, controller, woc.wf)
	makePodsPhase(ctx, woc, apiv1.PodSucceeded, withExitCode(0))
	woc = r4Operate(t, ctx, controller, woc.wf)
	dumpNodes(t, "after gen pod Succeeded, no task result seen", woc.wf)

	gen := woc.wf.Status.Nodes.FindByDisplayName("gen")
	require.NotNil(t, gen)
	t.Logf("gen phase=%s fulfilled=%v outputs=%+v", gen.Phase, gen.Fulfilled(), gen.Outputs)
	use := woc.wf.Status.Nodes.FindByDisplayName("use")
	if use != nil {
		t.Logf("use phase=%s message=%q", use.Phase, use.Message)
	}
	t.Logf("workflow phase=%s message=%q", woc.wf.Status.Phase, woc.wf.Status.Message)
	pods, err := listPods(ctx, woc)
	require.NoError(t, err)
	for _, p := range pods.Items {
		for _, c := range p.Spec.Containers {
			if c.Name == common.MainContainerName {
				t.Logf("pod %s main cmd=%v args=%v", p.Name, c.Command, c.Args)
			}
		}
	}
	woc2 := r4Operate(t, ctx, controller, woc.wf)
	dumpNodes(t, "one more reconcile", woc2.wf)
	t.Logf("workflow2 phase=%s message=%q", woc2.wf.Status.Phase, woc2.wf.Status.Message)
	pods2, _ := listPods(ctx, woc2)
	for _, p := range pods2.Items {
		for _, c := range p.Spec.Containers {
			if c.Name == common.MainContainerName {
				t.Logf("pod2 %s main cmd=%v", p.Name, c.Command)
			}
		}
	}
	assert.False(t, gen.Fulfilled() && gen.Phase == wfv1.NodeSucceeded && (gen.Outputs == nil || gen.Outputs.Result == nil),
		"gen is Succeeded and fulfilled with no outputs.result")
}

const tlaResource = `
apiVersion: argoproj.io/v1alpha1
kind: Workflow
metadata:
  name: tla-resource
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

// ResourceCrash: a resource pod's main (argoexec resource) writes the
// placeholder, then is OOM-killed. No aux container, not evicted.
func TestTLA_ResourcePodKilledAfterPlaceholder(t *testing.T) {
	t.Setenv("RECENTLY_STARTED_POD_DURATION", "0s")
	t.Setenv("RECENTLY_DELETED_POD_DURATION", "0s")
	t.Setenv("TASK_RESULT_TIMEOUT_DURATION", "0s")
	ctx := logging.TestContext(t.Context())
	wf := wfv1.MustUnmarshalWorkflow(tlaResource)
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

// Stale: a result with gen's node ID is left from a deleted workflow of the
// same name (owner GC not done). It carries label true and old outputs.
func TestTLA_StaleResultFromSameNameWorkflow(t *testing.T) {
	ctx := logging.TestContext(t.Context())
	wf := wfv1.MustUnmarshalWorkflow(tlaScriptResult)
	cancel, controller := newController(ctx, wf)
	defer cancel()

	genID := wf.NodeID("tla-race[0].gen")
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
