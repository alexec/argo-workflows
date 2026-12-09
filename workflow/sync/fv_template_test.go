//go:build fv

// Reproductions of the TemplateLock.tla traces (hack/fv/tla/sync) for
// template-level locks (#12039). Run: go test -tags fv -run TestFVTemplate ./workflow/sync/
package sync

import (
	"slices"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes/fake"

	wfv1 "github.com/argoproj/argo-workflows/v4/pkg/apis/workflow/v1alpha1"
	"github.com/argoproj/argo-workflows/v4/util/logging"
)

func fvNewManager(t *testing.T) *Manager {
	t.Helper()
	ctx := logging.TestContext(t.Context())
	kube := fake.NewClientset()
	sm, err := NewLockManager(ctx, kube, "", nil, GetSyncLimitFunc(kube), func(string) {}, func(string) bool { return true }, false)
	require.NoError(t, err)
	return sm
}

func fvTmplWf(name string, created time.Time) *wfv1.Workflow {
	return &wfv1.Workflow{ObjectMeta: metav1.ObjectMeta{Namespace: "default", Name: name, CreationTimestamp: metav1.NewTime(created)}}
}

// TLA+ trace (TemplateFront.cfg, NoStaleQueueEntry). Two nodes of one workflow
// wait for a template-level lock. The second node passes the front of the
// queue (isSameWorkflowNodeKeys compares the workflow name only) and takes the
// lock. tryAcquire must then take the key of the node that acquired out of the
// queue. Before #16613 it took the front key (pending.pop()): the node that
// holds the lock stayed in the queue as a stale front, and the node that waits
// was no longer in the queue, so no release notified it.
func TestFVTemplateSameWorkflowAcquireRemovesOwnKey(t *testing.T) {
	ctx := logging.TestContext(t.Context())
	sm := fvNewManager(t)
	t0 := time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)
	sync := &wfv1.Synchronization{Mutexes: []*wfv1.Mutex{{Name: "tmpl-mutex"}}}
	lockName := "default/Mutex/tmpl-mutex"

	w1 := fvTmplWf("w1", t0)
	w2 := fvTmplWf("w2", t0.Add(time.Second))
	ok, _, _, _, err := sm.TryAcquire(ctx, w1, "n1", sync)
	require.NoError(t, err)
	require.True(t, ok)
	// w2 has two nodes; "a" is first in the queue.
	for _, node := range []string{"a", "b"} {
		ok, _, _, _, err = sm.TryAcquire(ctx, w2, node, sync)
		require.NoError(t, err)
		require.False(t, ok)
	}
	// w1 completes. w2/b reconciles before w2/a and passes the front check.
	sm.Release(ctx, w1, "n1", sync)
	ok, _, _, _, err = sm.TryAcquire(ctx, w2, "b", sync)
	require.NoError(t, err)
	require.True(t, ok)

	pending, err := sm.syncLockMap[lockName].getCurrentPending(ctx)
	require.NoError(t, err)
	t.Logf("pending: %v", pending)
	assert.Equal(t, []string{"default/w2/a"}, pending, "the queue must hold the waiting node only: the key of the node that holds the lock is stale")
}

// TLA+ trace (TemplateMulti.cfg, NoStaleQueueEntry). A template has two locks.
// A node that waits for both is in both queues, but its status records only the
// first lock that failed (markNodeWaitingForLock). ReleaseAll removes the node
// from that one queue, so a workflow that ends while it waits leaves a stale key
// at the front of the other queue.
func TestFVTemplateEndedWorkflowLeavesKeyInSecondLockQueue(t *testing.T) {
	ctx := logging.TestContext(t.Context())
	sm := fvNewManager(t)
	t0 := time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)
	sync := &wfv1.Synchronization{Mutexes: []*wfv1.Mutex{{Name: "tmpl-a"}, {Name: "tmpl-b"}}}

	holder := fvTmplWf("holder", t0)
	ended := fvTmplWf("ended", t0.Add(time.Second))
	waiter := fvTmplWf("waiter", t0.Add(2*time.Second))

	// 1. holder takes both locks for node n1.
	ok, _, _, _, err := sm.TryAcquire(ctx, holder, "n1", sync)
	require.NoError(t, err)
	require.True(t, ok)
	// 2. ended/n2 waits. handleSynchronization records the first failed lock.
	ok, _, _, failed, err := sm.TryAcquire(ctx, ended, "n2", sync)
	require.NoError(t, err)
	require.False(t, ok)
	ended.Status.Nodes = wfv1.Nodes{}
	ended.Status.Nodes.Set(ctx, "n2", wfv1.NodeStatus{ID: "n2", Name: "n2", Phase: wfv1.NodePending, SynchronizationStatus: &wfv1.NodeSynchronizationStatus{Waiting: failed}})
	// 3. ended is terminated: operator.go:861 -> ReleaseAll.
	sm.ReleaseAll(ctx, ended)
	// 4. holder completes.
	sm.Release(ctx, holder, "n1", sync)
	// 5. waiter/n3 is the only live waiter and both locks are free.
	for _, lock := range []string{"default/Mutex/tmpl-a", "default/Mutex/tmpl-b"} {
		pending, err := sm.syncLockMap[lock].getCurrentPending(ctx)
		require.NoError(t, err)
		assert.False(t, slices.Contains(pending, "default/ended/n2"), "%s: queue has the key of an ended workflow: %v", lock, pending)
	}
	for i := range 3 {
		ok, _, msg, _, err := sm.TryAcquire(ctx, waiter, "n3", sync)
		require.NoError(t, err)
		t.Logf("waiter attempt %d: acquired=%v msg=%q", i, ok, msg)
		if i == 2 {
			assert.True(t, ok, "waiter must acquire two free locks; the ended workflow's key blocks the queue front")
		}
	}
}
