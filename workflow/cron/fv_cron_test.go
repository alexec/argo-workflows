//go:build fv

package cron

import (
	"context"
	"testing"
	"time"

	argosync "github.com/argoproj/pkg/sync"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	corev1 "k8s.io/api/core/v1"
	v1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/apimachinery/pkg/watch"
	"k8s.io/client-go/informers"
	"k8s.io/client-go/tools/cache"

	"github.com/argoproj/argo-workflows/v4/pkg/apis/workflow/v1alpha1"
	"github.com/argoproj/argo-workflows/v4/pkg/client/clientset/versioned/fake"
	"github.com/argoproj/argo-workflows/v4/util/logging"
	"github.com/argoproj/argo-workflows/v4/util/telemetry"
	"github.com/argoproj/argo-workflows/v4/workflow/metrics"
	"github.com/argoproj/argo-workflows/v4/workflow/util"
)

// Reproduction tests for hack/fv/tla/cron/CronWf.tla. Each one fails while its bug is there.

type fvCron struct {
	woc *cronWfOperationCtx
	cs  *fake.Clientset
}

// newFVCron makes an operation context whose in-memory CronWorkflow is `snapshot`, while the
// API server holds `server` (the informer copy is behind the server).
func newFVCron(t *testing.T, ctx context.Context, policy v1alpha1.ConcurrencyPolicy, server, snapshot *v1alpha1.CronWorkflow, wfs ...*v1alpha1.Workflow) fvCron {
	t.Helper()
	testMetrics, err := metrics.New(ctx, telemetry.TestScopeName, telemetry.TestScopeName, &telemetry.MetricsConfig{}, metrics.Callbacks{})
	require.NoError(t, err)
	objs := []runtime.Object{server.DeepCopy()}
	for _, wf := range wfs {
		objs = append(objs, wf)
	}
	cs := fake.NewClientset(objs...)
	return fvCron{cs: cs, woc: &cronWfOperationCtx{
		wfClientset: cs,
		wfClient:    cs.ArgoprojV1alpha1().Workflows(server.Namespace),
		cronWfIf:    cs.ArgoprojV1alpha1().CronWorkflows(server.Namespace),
		cronWf:      snapshot,
		log:         logging.RequireLoggerFromContext(ctx),
		metrics:     testMetrics,
		ctx:         ctx,
	}}
}

func fvCronWf(policy v1alpha1.ConcurrencyPolicy) *v1alpha1.CronWorkflow {
	var cronWf v1alpha1.CronWorkflow
	v1alpha1.MustUnmarshal("@testdata/scheduled-wf.yaml", &cronWf)
	cronWf.Spec.Schedules = []string{"0 * * * *"}
	cronWf.Spec.Timezone = "UTC"
	cronWf.Spec.StartingDeadlineSeconds = new(int64(3 * 60 * 60))
	cronWf.Spec.ConcurrencyPolicy = policy
	cronWf.SetSchedule(cronWf.Spec.GetScheduleWithTimezoneString())
	return &cronWf
}

func fvRef(cronWf *v1alpha1.CronWorkflow, at time.Time) corev1.ObjectReference {
	return corev1.ObjectReference{
		Kind: "Workflow", APIVersion: "argoproj.io/v1alpha1",
		Name: getChildWorkflowName(cronWf.Name, at), Namespace: cronWf.Namespace,
		UID: types.UID("uid-" + getChildWorkflowName(cronWf.Name, at)),
	}
}

// TestFVStaleRunDoesNotRevertLastScheduledTime is the trace of Duplicate.cfg (#14071).
// A run with an old copy of the CronWorkflow ends without submitting (Forbid sees a stale active
// workflow). persistUpdate still sends the old lastScheduledTime and moves the server value back.
func TestFVStaleRunDoesNotRevertLastScheduledTime(t *testing.T) {
	ctx := logging.TestContext(t.Context())
	t1 := time.Now().UTC().Truncate(time.Hour).Add(-time.Hour)
	t2 := t1.Add(time.Hour)

	server := fvCronWf(v1alpha1.ForbidConcurrent)
	server.Status.LastScheduledTime = &v1.Time{Time: t2} // another run already recorded t2
	server.Status.Active = []corev1.ObjectReference{fvRef(server, t2)}

	stale := fvCronWf(v1alpha1.ForbidConcurrent)
	stale.Status.LastScheduledTime = &v1.Time{Time: t1}
	stale.Status.Active = []corev1.ObjectReference{fvRef(stale, t1)}

	c := newFVCron(t, ctx, v1alpha1.ForbidConcurrent, server, stale)
	c.woc.run(ctx, t2)

	got, err := c.cs.ArgoprojV1alpha1().CronWorkflows(server.Namespace).Get(ctx, server.Name, v1.GetOptions{})
	require.NoError(t, err)
	require.NotNil(t, got.Status.LastScheduledTime)
	assert.Equal(t, t2.Unix(), got.Status.LastScheduledTime.Unix(),
		"a run that did not submit moved lastScheduledTime back from %v to %v, so %v is a missed run again", t2, got.Status.LastScheduledTime.Time, t2)
}

// TestFVReplaceDoesNotStopItsOwnWorkflow is the trace of ReplaceSelf.cfg (#14022).
// syncAll already put the workflow of slot t2 in status.active, but lastScheduledTime is still t1,
// so processNextCronItem runs t2 again. Replace then stops the workflow of t2 itself.
func TestFVReplaceDoesNotStopItsOwnWorkflow(t *testing.T) {
	ctx := logging.TestContext(t.Context())
	t1 := time.Now().UTC().Truncate(time.Hour).Add(-time.Hour)
	t2 := t1.Add(time.Hour)

	cronWf := fvCronWf(v1alpha1.ReplaceConcurrent)
	cronWf.Status.LastScheduledTime = &v1.Time{Time: t1}
	cronWf.Status.Active = []corev1.ObjectReference{fvRef(cronWf, t2)}
	running := &v1alpha1.Workflow{ObjectMeta: v1.ObjectMeta{
		Name: getChildWorkflowName(cronWf.Name, t2), Namespace: cronWf.Namespace, UID: fvRef(cronWf, t2).UID,
	}, Status: v1alpha1.WorkflowStatus{Phase: v1alpha1.WorkflowRunning}}

	c := newFVCron(t, ctx, v1alpha1.ReplaceConcurrent, cronWf, cronWf.DeepCopy(), running)
	c.woc.run(ctx, t2)

	wf, err := c.cs.ArgoprojV1alpha1().Workflows(cronWf.Namespace).Get(ctx, running.Name, v1.GetOptions{})
	require.NoError(t, err)
	assert.Empty(t, wf.Spec.Shutdown, "Replace stopped the workflow of the run that is doing the replacing (Stopped with strategy 'Terminate')")
}

type fvGenericInformer struct{ inf cache.SharedIndexInformer }

func (g fvGenericInformer) Informer() cache.SharedIndexInformer { return g.inf }
func (g fvGenericInformer) Lister() cache.GenericLister         { return nil }

var _ informers.GenericInformer = fvGenericInformer{}

func fvInformer() cache.SharedIndexInformer {
	return cache.NewSharedIndexInformer(&cache.ListWatch{
		ListFunc:  func(v1.ListOptions) (runtime.Object, error) { return &unstructured.UnstructuredList{}, nil },
		WatchFunc: func(v1.ListOptions) (watch.Interface, error) { return watch.NewEmptyWatch(), nil },
	}, &unstructured.Unstructured{}, 0, cache.Indexers{})
}

// TestFVSyncAllKeepsActiveWhileWorkflowInformerIsNotSynced is the trace of RestartForbid.cfg.
// After a restart the workflow informer has not listed yet, so the lister returns no workflow.
// syncAll then removes every workflow from status.active, and Forbid starts a second workflow.
func TestFVSyncAllKeepsActiveWhileWorkflowInformerIsNotSynced(t *testing.T) {
	ctx := logging.TestContext(t.Context())
	at := time.Now().UTC().Truncate(time.Hour)

	cronWf := fvCronWf(v1alpha1.ForbidConcurrent)
	cronWf.UID = "cron-uid"
	cronWf.Status.LastScheduledTime = &v1.Time{Time: at}
	cronWf.Status.Active = []corev1.ObjectReference{fvRef(cronWf, at)}
	c := newFVCron(t, ctx, v1alpha1.ForbidConcurrent, cronWf, cronWf.DeepCopy())

	cronUn := &unstructured.Unstructured{}
	obj, err := runtime.DefaultUnstructuredConverter.ToUnstructured(cronWf)
	require.NoError(t, err)
	cronUn.Object = obj
	cronInf := fvInformer()
	require.NoError(t, cronInf.GetStore().Add(cronUn))

	wfInf := fvInformer() // never started: HasSynced() is false
	require.False(t, wfInf.HasSynced())

	cc := &Controller{
		wfClientset:    c.cs,
		cronWfInformer: fvGenericInformer{cronInf},
		wfLister:       util.NewWorkflowLister(ctx, wfInf),
		metrics:        c.woc.metrics,
		logger:         logging.RequireLoggerFromContext(ctx),
		keyLock:        argosync.NewKeyLock(),
	}
	cc.syncAll(ctx)

	got, err := c.cs.ArgoprojV1alpha1().CronWorkflows(cronWf.Namespace).Get(ctx, cronWf.Name, v1.GetOptions{})
	require.NoError(t, err)
	assert.Len(t, got.Status.Active, 1, "syncAll emptied status.active from a workflow list that was not synced")
}
