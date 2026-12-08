//go:build fv

// Reproductions of the SyncLock.tla counterexamples (hack/fv/tla/sync).
// Each test fails while its bug is not fixed. Run: go test -tags fv -run TestFV ./workflow/sync/
package sync

import (
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes/fake"

	wfv1 "github.com/argoproj/argo-workflows/v4/pkg/apis/workflow/v1alpha1"
	"github.com/argoproj/argo-workflows/v4/util/logging"
)

func fvMutexWf(ns, name string, created time.Time, mutexNs string) *wfv1.Workflow {
	wf := wfv1.MustUnmarshalWorkflow("@testdata/sync_manager/wf-with-mutex.yaml")
	wf.Namespace = ns
	wf.Name = name
	wf.CreationTimestamp = metav1.NewTime(created)
	wf.Status = wfv1.WorkflowStatus{}
	if mutexNs != "" {
		wf.Spec.Synchronization.Mutexes[0].Namespace = mutexNs
	}
	return wf
}

// TLA+ trace (Mutex.cfg, NoStaleQueueEntry): a workflow that first waits for a
// mutex while nothing holds it records no Waiting entry, so ReleaseAll on
// terminate leaves its key in the queue, and the key blocks the mutex.
func TestFVTerminatedPendingWorkflowBlocksMutex(t *testing.T) {
	ctx := logging.TestContext(t.Context())
	kube := fake.NewClientset()
	sm, err := NewLockManager(ctx, kube, "", nil, GetSyncLimitFunc(kube), func(string) {}, func(string) bool { return true }, false)
	require.NoError(t, err)

	t0 := time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)
	wf1 := fvMutexWf("default", "one", t0, "")
	wf2 := fvMutexWf("default", "two", t0.Add(1*time.Second), "")
	wf3 := fvMutexWf("default", "three", t0.Add(2*time.Second), "")
	wf4 := fvMutexWf("default", "four", t0.Add(3*time.Second), "")
	sync := wf1.Spec.Synchronization
	lockName := "default/Mutex/my-mutex"

	// 1. wf1 acquires.
	ok, _, _, _, err := sm.TryAcquire(ctx, wf1, "", sync)
	require.NoError(t, err)
	require.True(t, ok)
	// 2. wf2 waits behind wf1 (Waiting recorded: there is a holder).
	ok, _, _, _, err = sm.TryAcquire(ctx, wf2, "", sync)
	require.NoError(t, err)
	require.False(t, ok)
	// 3. wf1 completes: persistUpdates -> ReleaseAll. wf2 is notified.
	sm.ReleaseAll(ctx, wf1)
	// 4. wf3 reconciles before wf2: front is wf2, no holder.
	ok, _, msg, _, err := sm.TryAcquire(ctx, wf3, "", sync)
	require.NoError(t, err)
	require.False(t, ok)
	t.Logf("wf3 waiting message: %q", msg)
	t.Logf("wf3 Mutex status: %+v", wf3.Status.Synchronization.Mutex)
	assert.Empty(t, wf3.Status.Synchronization.Mutex.Waiting, "MutexStatus.LockWaiting recorded nothing")
	// 5. wf3 is terminated while Pending: operator.go:627 -> ReleaseAll.
	sm.ReleaseAll(ctx, wf3)
	// 6. wf2 acquires and completes.
	ok, _, _, _, err = sm.TryAcquire(ctx, wf2, "", sync)
	require.NoError(t, err)
	require.True(t, ok)
	sm.ReleaseAll(ctx, wf2)

	pending, err := sm.syncLockMap[lockName].getCurrentPending(ctx)
	require.NoError(t, err)
	t.Logf("pending after wf3 terminated and wf2 released: %v", pending)
	// 7. wf4: the mutex is free and wf4 is the only live waiter.
	for i := range 3 {
		ok, _, msg, _, err = sm.TryAcquire(ctx, wf4, "", sync)
		require.NoError(t, err)
		t.Logf("wf4 attempt %d: acquired=%v msg=%q", i, ok, msg)
	}
	assert.True(t, ok, "wf4 must acquire the free mutex; it is blocked by the terminated workflow's queue entry")
}

// TLA+ trace (NsCollision.cfg, NoQueueJump): isSameWorkflowNodeKeys compares
// names only, so a same-named workflow in another namespace passes the front
// of the queue of a shared lock.
func TestFVSameNameOtherNamespaceJumpsQueue(t *testing.T) {
	ctx := logging.TestContext(t.Context())
	kube := fake.NewClientset()
	sm, err := NewLockManager(ctx, kube, "", nil, GetSyncLimitFunc(kube), func(string) {}, func(string) bool { return true }, false)
	require.NoError(t, err)

	t0 := time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)
	holder := fvMutexWf("team-a", "other", t0, "shared")
	first := fvMutexWf("team-a", "deploy", t0.Add(1*time.Second), "shared")
	second := fvMutexWf("team-b", "deploy", t0.Add(2*time.Second), "shared")
	sync := holder.Spec.Synchronization

	ok, _, _, _, err := sm.TryAcquire(ctx, holder, "", sync)
	require.NoError(t, err)
	require.True(t, ok)
	ok, _, _, _, err = sm.TryAcquire(ctx, first, "", sync)
	require.NoError(t, err)
	require.False(t, ok)
	ok, _, _, _, err = sm.TryAcquire(ctx, second, "", sync)
	require.NoError(t, err)
	require.False(t, ok)
	sm.ReleaseAll(ctx, holder)

	// team-b/deploy reconciles first, but team-a/deploy is at the front.
	ok, _, msg, _, err := sm.TryAcquire(ctx, second, "", sync)
	require.NoError(t, err)
	t.Logf("team-b/deploy: acquired=%v msg=%q", ok, msg)
	assert.False(t, ok, "team-b/deploy must wait: team-a/deploy is at the front of the queue")
	ok, _, msg, _, err = sm.TryAcquire(ctx, first, "", sync)
	require.NoError(t, err)
	t.Logf("team-a/deploy: acquired=%v msg=%q", ok, msg)
}
