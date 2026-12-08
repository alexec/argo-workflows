//go:build fv

// Reproduction of the paging bug that the go2lean model hack/fv/models/paging found.
// The test fails while its bug is not fixed. Run: go test -tags fv -run TestFVPaging ./server/workflow/
package workflow

import (
	"context"
	"fmt"
	"testing"
	"time"

	authorizationv1 "k8s.io/api/authorization/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	k8stypes "k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/kubernetes/fake"
	ktesting "k8s.io/client-go/testing"

	"github.com/argoproj/argo-workflows/v4/persist/sqldb"
	"github.com/argoproj/argo-workflows/v4/pkg/apiclient/k8sproto"
	workflowpkg "github.com/argoproj/argo-workflows/v4/pkg/apiclient/workflow"
	"github.com/argoproj/argo-workflows/v4/pkg/apis/workflow/v1alpha1"
	v1alpha "github.com/argoproj/argo-workflows/v4/pkg/client/clientset/versioned/fake"
	"github.com/argoproj/argo-workflows/v4/server/auth"
	"github.com/argoproj/argo-workflows/v4/server/clusterworkflowtemplate"
	sutils "github.com/argoproj/argo-workflows/v4/server/utils"
	"github.com/argoproj/argo-workflows/v4/server/workflow/store"
	"github.com/argoproj/argo-workflows/v4/server/workflowtemplate"
	"github.com/argoproj/argo-workflows/v4/util/instanceid"
	"github.com/argoproj/argo-workflows/v4/util/logging"
	"github.com/argoproj/argo-workflows/v4/workflow/common"
)

// fvArchive has the SQL semantics of persist/sqldb/workflow_archive.go over a
// slice: limit/offset windows (limit 0 = all), HasMoreWorkflows = a row at
// index Offset+Limit.
type fvArchive struct {
	sqldb.WorkflowArchive
	items v1alpha1.Workflows
}

func (a *fvArchive) window(o sutils.ListOptions) v1alpha1.Workflows {
	if o.Limit == 0 {
		return a.items
	}
	if o.Offset >= len(a.items) {
		return nil
	}
	return a.items[o.Offset:min(len(a.items), o.Offset+o.Limit)]
}
func (a *fvArchive) ListWorkflows(_ context.Context, o sutils.ListOptions) (v1alpha1.Workflows, error) {
	return a.window(o), nil
}
func (a *fvArchive) CountWorkflows(context.Context, sutils.ListOptions) (int64, error) {
	return int64(len(a.items)), nil
}
func (a *fvArchive) HasMoreWorkflows(_ context.Context, o sutils.ListOptions) (bool, error) {
	return len(a.items) > o.Offset+o.Limit, nil
}

type fvOffload struct{ sqldb.OffloadNodeStatusRepo }

func (fvOffload) IsEnabled() bool { return false }

func fvServer(t *testing.T, live, archived int) (workflowpkg.WorkflowServiceServer, context.Context) {
	kube := fake.NewClientset()
	kube.PrependReactor("create", "selfsubjectaccessreviews", func(ktesting.Action) (bool, runtime.Object, error) {
		return true, &authorizationv1.SelfSubjectAccessReview{Status: authorizationv1.SubjectAccessReviewStatus{Allowed: true}}, nil
	})
	wfc := v1alpha.NewClientset()
	ctx := logging.TestContext(t.Context())
	ctx = context.WithValue(context.WithValue(ctx, auth.WfKey, wfc), auth.KubeKey, kube)
	iid := instanceid.NewService("")
	st, err := store.NewSQLiteStore(iid)
	if err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	for i := range live {
		wf := &v1alpha1.Workflow{ObjectMeta: metav1.ObjectMeta{Namespace: "ns", Name: fmt.Sprintf("live-%d", i), UID: k8stypes.UID("uid-live-" + fmt.Sprint(i)),
			CreationTimestamp: metav1.Time{Time: now.Add(-time.Duration(i) * time.Minute)},
			Labels:            map[string]string{common.LabelKeyPhase: "Running"}}}
		if err := st.Add(wf); err != nil {
			t.Fatal(err)
		}
	}
	var arc sqldb.WorkflowArchive = sqldb.NullWorkflowArchive
	if archived > 0 {
		a := &fvArchive{}
		for i := range archived {
			a.items = append(a.items, v1alpha1.Workflow{ObjectMeta: metav1.ObjectMeta{Namespace: "ns", Name: fmt.Sprintf("archived-%d", i)}})
		}
		arc = a
	}
	all := metav1.NamespaceAll
	s := NewServer(ctx, iid, fvOffload{}, arc, wfc, st, st, workflowtemplate.NewClientStore(), clusterworkflowtemplate.NewClientStore(), nil, &all, nil)
	return s, ctx
}

// TestFVPaging walks pages with limit 5, as the UI does, and counts what it reaches.
func TestFVPaging(t *testing.T) {
	for _, c := range []struct{ live, archived int }{{7, 0}, {3, 4}, {12, 3}} {
		s, ctx := fvServer(t, c.live, c.archived)
		seen, cont, pages := 0, "", 0
		for {
			l, err := s.ListWorkflows(ctx, &workflowpkg.WorkflowListRequest{Namespace: "ns", ListOptions: &k8sproto.ListOptions{Limit: 5, Continue: cont}})
			if err != nil {
				t.Fatal(err)
			}
			pages++
			seen += len(l.Items)
			t.Logf("live=%d archived=%d page %d: %d items, continue=%q", c.live, c.archived, pages, len(l.Items), l.Continue)
			if l.Continue == "" || pages > 10 {
				break
			}
			cont = l.Continue
		}
		if seen != c.live+c.archived {
			t.Errorf("live=%d archived=%d: paging with limit 5 reached %d of %d workflows", c.live, c.archived, seen, c.live+c.archived)
		}
	}
}
