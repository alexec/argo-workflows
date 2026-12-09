//go:build fv

// Reproductions of the stuck-running counterexamples (hack/fv/tla/stuckrunning).
// Each test fails while its bug is not fixed. Run: go test -tags fv -run TestFV ./workflow/controller/
package controller

import (
	"strings"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	apiv1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	wfv1 "github.com/argoproj/argo-workflows/v4/pkg/apis/workflow/v1alpha1"
	"github.com/argoproj/argo-workflows/v4/util/logging"
	"github.com/argoproj/argo-workflows/v4/workflow/common"
)

func fvDeletionGCWorkflowDone(name string) *wfv1.Workflow {
	wf := wfv1.MustUnmarshalWorkflow(`
metadata:
  name: ` + name + `
  labels:
    workflows.argoproj.io/phase: Running
spec:
  entrypoint: main
  artifactGC:
    strategy: OnWorkflowDeletion
  templates:
    - name: main
      container:
        image: my-image
      outputs:
        artifacts:
          - name: out
            path: /tmp/out
            s3:
              key: out
status:
  phase: Running
`)
	synced := true
	wf.Status.Nodes = wfv1.Nodes{
		name: wfv1.NodeStatus{
			ID: wf.NodeID(name), Name: name, DisplayName: name, Type: wfv1.NodeTypePod,
			TemplateName: "main", Phase: wfv1.NodeSucceeded, TaskResultSynced: &synced,
			StartedAt: wf.CreationTimestamp, FinishedAt: wf.CreationTimestamp,
			Outputs: &wfv1.Outputs{Artifacts: wfv1.Artifacts{{
				Name: "out", Path: "/tmp/out", ArtifactGC: &wfv1.ArtifactGC{Strategy: wfv1.ArtifactGCOnWorkflowDeletion},
				ArtifactLocation: wfv1.ArtifactLocation{S3: &wfv1.S3Artifact{Key: "out"}},
			}}},
		},
	}
	wf.Finalizers = []string{common.FinalizerArtifactGC}
	return wf
}

// Throttler.tla, config GCSlot: a workflow that ends with an OnWorkflowDeletion artifact GC keeps
// its finalizer until it is deleted, so reconciliationNeeded stays true and processNextItem never
// calls throttler.Remove. The ended workflow keeps its slot, and the next workflow is postponed.
func TestFVEndedWorkflowWithArtifactGCFinalizerKeepsParallelismSlot(t *testing.T) {
	ctx := logging.TestContext(t.Context())
	cancel, controller := newController(ctx,
		fvDeletionGCWorkflowDone("my-wf-0"),
		wfv1.MustUnmarshalWorkflow(`
metadata:
  name: my-wf-1
spec:
  entrypoint: main
  templates:
    - name: main
      container:
        image: my-image
`),
		func(x *WorkflowController) { x.Config.Parallelism = 1 },
	)
	defer cancel()

	// my-wf-0 is Running at startup, so throttler.Init gave it the only slot. It ends now.
	assert.True(t, controller.processNextItem(ctx))
	expectWorkflow(ctx, controller, "my-wf-0", func(wf *wfv1.Workflow) {
		require.NotNil(t, wf)
		require.Equal(t, wfv1.WorkflowSucceeded, wf.Status.Phase)
		require.Contains(t, wf.Finalizers, common.FinalizerArtifactGC, "the finalizer stays until deletion")
	})

	assert.True(t, controller.processNextItem(ctx))
	expectWorkflow(ctx, controller, "my-wf-1", func(wf *wfv1.Workflow) {
		require.NotNil(t, wf)
		assert.NotEqual(t, wfv1.WorkflowPending, wf.Status.Phase,
			"my-wf-1 is postponed: the ended my-wf-0 still holds the only parallelism slot (%q)", wf.Status.Message)
	})
}

const fvDaemonRetry = `
apiVersion: argoproj.io/v1alpha1
kind: Workflow
metadata:
  name: fv-daemon
  namespace: default
spec:
  entrypoint: main
  templates:
  - name: main
    steps:
    - - name: monitor
        template: monitor
    - - name: work
        template: work
  - name: work
    container:
      image: alpine
      command: [sleep, "40"]
  - name: monitor
    daemon: true
    retryStrategy:
      limit: 3
      retryPolicy: Always
    container:
      image: alpine
      command: [sleep, "1000"]
`

// Issue 14878, DaemonStepFails.cfg: a daemon with retryStrategy limit 3 fails at each attempt
// while a later step runs. At the retry limit the Steps template fails, so the workflow fails and
// the controller reconciles it no more, while the later step is still Running in the status.
func TestFVWorkflowEndsWhileStepAfterDaemonRuns(t *testing.T) {
	ctx := logging.TestContext(t.Context())
	wf := wfv1.MustUnmarshalWorkflow(fvDaemonRetry)
	cancel, controller := newController(ctx, wf)
	defer cancel()
	woc := r4Operate(t, ctx, controller, wf)
	isMonitor := func(n *wfv1.NodeStatus) bool {
		return strings.Contains(n.Name, "monitor") && n.Type == wfv1.NodeTypePod
	}
	for range 4 {
		setPodPhases(ctx, woc, func(n *wfv1.NodeStatus) apiv1.PodPhase {
			if isMonitor(n) {
				return apiv1.PodRunning
			}
			return ""
		}, func(pod *apiv1.Pod, _ *wfOperationCtx) { pod.Status.PodIP = "10.0.0.1" })
		woc = r4Operate(t, ctx, controller, woc.wf)
		setPodPhases(ctx, woc, func(n *wfv1.NodeStatus) apiv1.PodPhase {
			if isMonitor(n) {
				return apiv1.PodFailed
			}
			return ""
		}, withExitCode(143))
		for range 3 {
			woc = r4Operate(t, ctx, controller, woc.wf)
		}
	}
	dumpNodes(t, "retry limit reached", woc.wf)
	if woc.wf.Status.Phase.Completed() {
		for _, n := range woc.wf.Status.Nodes {
			assert.True(t, n.Fulfilled(), "node %s is %s though the workflow is %s: nothing reconciles it any more", n.Name, n.Phase, woc.wf.Status.Phase)
		}
	}
	// the work step ends: the workflow fails, with every node finished
	setPodPhases(ctx, woc, func(n *wfv1.NodeStatus) apiv1.PodPhase {
		if strings.Contains(n.Name, "work") {
			return apiv1.PodSucceeded
		}
		return ""
	}, withExitCode(0))
	for range 3 {
		woc = r4Operate(t, ctx, controller, woc.wf)
	}
	dumpNodes(t, "work ended", woc.wf)
	assert.Equal(t, wfv1.WorkflowFailed, woc.wf.Status.Phase)
	for _, n := range woc.wf.Status.Nodes {
		assert.True(t, n.Fulfilled(), "node %s is %s", n.Name, n.Phase)
	}
}

// Issue 14878, second effect: a daemon pod that is deleted leaves its node Error and the Retry
// node Running, and no new attempt starts (its step group finished when the daemon started).
func TestFVDeletedDaemonPodIsRetried(t *testing.T) {
	t.Setenv("RECENTLY_STARTED_POD_DURATION", "0s")
	t.Setenv("RECENTLY_DELETED_POD_DURATION", "0s")
	ctx := logging.TestContext(t.Context())
	wf := wfv1.MustUnmarshalWorkflow(fvDaemonRetry)
	cancel, controller := newController(ctx, wf)
	defer cancel()

	woc := r4Operate(t, ctx, controller, wf)
	makePodsPhase(ctx, woc, apiv1.PodRunning, func(pod *apiv1.Pod, _ *wfOperationCtx) { pod.Status.PodIP = "10.0.0.1" })
	woc = r4Operate(t, ctx, controller, woc.wf)
	for _, obj := range controller.PodController.TestingPodInformer().GetStore().List() {
		pod := obj.(*apiv1.Pod)
		if strings.Contains(pod.Annotations[common.AnnotationKeyNodeName], "monitor") {
			require.NoError(t, controller.kubeclientset.CoreV1().Pods(pod.Namespace).Delete(ctx, pod.Name, metav1.DeleteOptions{}))
			require.NoError(t, controller.PodController.TestingPodInformer().GetStore().Delete(obj))
		}
	}
	for range 3 {
		woc = r4Operate(t, ctx, controller, woc.wf)
	}
	dumpNodes(t, "daemon pod deleted", woc.wf)
	retry := woc.wf.Status.Nodes.FindByDisplayName("monitor")
	require.NotNil(t, retry)
	_, err := woc.wf.GetNodeByName("fv-daemon[0].monitor(1)")
	require.NoError(t, err, "the Retry node is %s with its daemon in Error, and makes no new attempt", retry.Phase)
}
