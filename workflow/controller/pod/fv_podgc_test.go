//go:build fv

// Reproductions of the PodGC.tla counterexamples (hack/fv/tla/podgc, #11588).
// Each test fails while its bug is not fixed. Run: go test -tags fv -run TestFV ./workflow/controller/pod/
package pod

import (
	"context"
	"errors"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	apiv1 "k8s.io/api/core/v1"
	apierr "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/client-go/kubernetes/fake"
	k8stesting "k8s.io/client-go/testing"
	"k8s.io/client-go/tools/cache"
	"k8s.io/client-go/util/workqueue"

	"github.com/argoproj/argo-workflows/v4/config"
	"github.com/argoproj/argo-workflows/v4/pkg/apis/workflow"
	"github.com/argoproj/argo-workflows/v4/util/logging"
	"github.com/argoproj/argo-workflows/v4/workflow/common"
)

// fvController is a pod controller as it is after a restart: an empty cleanup
// queue, a workflow informer that holds the workflows in `wfs`.
func fvController(t *testing.T, wfs ...*unstructured.Unstructured) *Controller {
	t.Helper()
	ctx := logging.TestContext(t.Context())
	informer := cache.NewSharedIndexInformer(&cache.ListWatch{}, &unstructured.Unstructured{}, 0, cache.Indexers{})
	for _, wf := range wfs {
		require.NoError(t, informer.GetIndexer().Add(wf))
	}
	queue := workqueue.NewTypedRateLimitingQueue(workqueue.DefaultTypedControllerRateLimiter[string]())
	t.Cleanup(queue.ShutDown)
	client := fake.NewClientset()
	return &Controller{
		config:        &config.Config{},
		kubeclientset: client,
		wfInformer:    informer,
		podInformer:   newInformer(client, new(""), new("ns")),
		workqueue:     queue,
		log:           logging.RequireLoggerFromContext(ctx),
		callBack:      func(context.Context, *apiv1.Pod, *apiv1.Pod) error { return nil },
	}
}

func fvWorkflow(name, phase string, completed bool) *unstructured.Unstructured {
	wf := &unstructured.Unstructured{Object: map[string]any{}}
	wf.SetKind(workflow.WorkflowKind)
	wf.SetNamespace("ns")
	wf.SetName(name)
	wf.SetLabels(map[string]string{common.LabelKeyCompleted: map[bool]string{true: "true", false: "false"}[completed]})
	_ = unstructured.SetNestedField(wf.Object, phase, "status", "phase")
	return wf
}

func fvFinishedPod(wfName, strategy string) *apiv1.Pod {
	isController := true
	return &apiv1.Pod{
		ObjectMeta: metav1.ObjectMeta{
			Namespace:       "ns",
			Name:            "pod",
			Annotations:     map[string]string{common.AnnotationKeyPodGCStrategy: strategy + "/0s"},
			OwnerReferences: []metav1.OwnerReference{{Kind: workflow.WorkflowKind, Name: wfName, Controller: &isController}},
		},
		Status: apiv1.PodStatus{Phase: apiv1.PodSucceeded},
	}
}

// TLA+ trace (Restart.cfg, NoLeakedPod): the workflow is persisted as completed,
// then the controller restarts before the cleanup of its pod runs. The cleanup
// queue is in memory, and a completed workflow is not reconciled again. The only
// thing left is the Add event of the pod, and commonPodEvent ignores a pod whose
// workflow still exists.
func TestFVPodOfCompletedWorkflowIsQueuedAfterRestart(t *testing.T) {
	ctx := logging.TestContext(t.Context())
	for _, strategy := range []string{"OnPodCompletion", "OnWorkflowCompletion", "OnPodSuccess"} {
		t.Run(strategy, func(t *testing.T) {
			c := fvController(t, fvWorkflow("done", "Succeeded", true))
			c.addPodEvent(ctx, fvFinishedPod("done", strategy))
			assert.True(t, c.TestingCleanupQueued("ns/pod/deletePod"),
				"the pod of a completed workflow stays: nothing queued its deletion after the restart")
		})
	}
}

// A pod of a workflow that is still running is not deleted by its event: the
// workflow's own reconcile decides.
func TestFVPodOfRunningWorkflowIsNotQueuedByEvent(t *testing.T) {
	ctx := logging.TestContext(t.Context())
	c := fvController(t, fvWorkflow("live", "Running", false))
	c.addPodEvent(ctx, fvFinishedPod("live", "OnPodCompletion"))
	assert.False(t, c.TestingCleanupQueued("ns/pod/deletePod"))
}

// commonPodEvent has empty cases for OnWorkflowCompletion and OnPodCompletion in
// the orphaned-pod switch. Go does not fall through, so only OnPodSuccess
// deletes an orphaned pod.
func TestFVOrphanedPodIsQueuedForOnCompletionStrategies(t *testing.T) {
	ctx := logging.TestContext(t.Context())
	for _, strategy := range []string{"OnPodCompletion", "OnWorkflowCompletion", "OnPodSuccess"} {
		t.Run(strategy, func(t *testing.T) {
			c := fvController(t) // the workflow is gone
			c.addPodEvent(ctx, fvFinishedPod("gone", strategy))
			assert.True(t, c.TestingCleanupQueued("ns/pod/deletePod"), "the orphaned pod stays")
		})
	}
}

// TLA+ trace (DeleteError.cfg, NoLeakedPod): the delete fails with a server
// error (HTTP 500). processNextPodCleanupItem retries only transient errors and
// conflicts, so the request is dropped. A completed workflow is not reconciled
// again, so the pod stays.
func TestFVCleanupRetriesServerError(t *testing.T) {
	ctx := logging.TestContext(t.Context())
	c := fvController(t)
	c.kubeclientset.(*fake.Clientset).PrependReactor("delete", "pods", func(k8stesting.Action) (bool, runtime.Object, error) {
		return true, nil, apierr.NewInternalError(errors.New("admission webhook unavailable"))
	})
	c.queuePodForCleanup(ctx, "ns", "pod", deletePod)
	require.True(t, c.processNextPodCleanupItem(ctx))
	assert.True(t, c.TestingCleanupQueued("ns/pod/deletePod"), "the delete failed with a server error and nothing retries it")
}
