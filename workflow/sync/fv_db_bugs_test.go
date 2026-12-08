//go:build fv && !windows

// Reproduction of the MixedTx.tla counterexample (hack/fv/tla/sync). It needs Docker.
// The test fails while its bug is not fixed. Run: go test -tags fv -run TestFVAbortedTx ./workflow/sync/
package sync

import (
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	wfv1 "github.com/argoproj/argo-workflows/v4/pkg/apis/workflow/v1alpha1"
	"github.com/argoproj/argo-workflows/v4/util/logging"
	"github.com/argoproj/argo-workflows/v4/util/sqldb"
)

// TLA+ trace (MixedTx.cfg, NoStaleHolder): the in-memory mutex taken inside
// an aborted database transaction is not given back, and the workflow status
// does not record it, so ReleaseAll cannot release it.
func TestFVAbortedTxLeaksInMemoryMutex(t *testing.T) {
	ctx := logging.TestContext(t.Context())
	info, cleanup, cfg, err := createTestDBSession(ctx, t, sqldb.Postgres)
	require.NoError(t, err)
	defer cleanup()

	sm := createLockManager(ctx, info.SessionProxy, &cfg, nil, func(string) {}, func(string) bool { return true })
	require.NotNil(t, sm)

	wfA := wfv1.MustUnmarshalWorkflow(wfWithMemoryAndDatabaseMutex)
	wfA.Name = "wf-a"
	memKey := "default/Mutex/shared"
	dbKey := "default/Database/shared"
	// The database mutex fails every attempt with a serialization conflict
	// (the same stub the repository's conflict test uses).
	sm.syncLockMap[dbKey] = &stubLock{poisonedLock: newPoisonedLock(dbKey, ""), tryAcquireErr: conflictErrForDBType(sqldb.Postgres)}

	ok, _, _, _, err := sm.TryAcquire(ctx, wfA, "", wfA.Spec.Synchronization)
	require.Error(t, err)
	require.False(t, ok)
	holders, _ := sm.syncLockMap[memKey].getCurrentHolders(ctx)
	t.Logf("after the failed TryAcquire: in-memory holders=%v, status=%+v", holders, wfA.Status.Synchronization.Mutex)

	// wf-a ends without a later successful TryAcquire (terminated, or failed
	// on a non-retryable error): ReleaseAll reads the status.
	sm.ReleaseAll(ctx, wfA)
	holders, _ = sm.syncLockMap[memKey].getCurrentHolders(ctx)
	t.Logf("after ReleaseAll(wf-a): in-memory holders=%v", holders)

	// wf-b needs only the in-memory mutex.
	wfB := wfv1.MustUnmarshalWorkflow("@testdata/sync_manager/wf-with-mutex.yaml")
	wfB.Name = "wf-b"
	wfB.Spec.Synchronization.Mutexes[0].Name = "shared"
	ok, _, msg, _, err := sm.TryAcquire(ctx, wfB, "", wfB.Spec.Synchronization)
	require.NoError(t, err)
	t.Logf("wf-b: acquired=%v msg=%q", ok, msg)
	assert.True(t, ok, "wf-b must acquire: the only other user of the mutex has ended")
}
