package util

import (
	"strings"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	wfv1 "github.com/argoproj/argo-workflows/v4/pkg/apis/workflow/v1alpha1"
	"github.com/argoproj/argo-workflows/v4/util/logging"
)

// #11072: `argo retry` and `argo archive retry` of a workflow whose HTTP template and HTTP exit
// handler both failed. The exit handler nodes (not pods) must not carry over, so the exit handler
// runs again, and the failed HTTP node must be reset.
func TestFormulateRetryWorkflowHTTPOnExit(t *testing.T) {
	ctx := logging.TestContext(t.Context())
	name := "http-template"
	wf := &wfv1.Workflow{
		ObjectMeta: metav1.ObjectMeta{Name: name},
		Status: wfv1.WorkflowStatus{
			Phase: wfv1.WorkflowFailed,
			Nodes: wfv1.Nodes{},
		},
	}
	add := func(n wfv1.NodeStatus) {
		n.ID = wf.NodeID(n.Name)
		wf.Status.Nodes.Set(ctx, n.ID, n)
	}
	add(wfv1.NodeStatus{Name: name, Type: wfv1.NodeTypeHTTP, TemplateName: "main", Phase: wfv1.NodeFailed, Message: "received non-2xx response code: 404"})
	add(wfv1.NodeStatus{Name: name + ".onExit", Type: wfv1.NodeTypeHTTP, TemplateName: "exit-handler", Phase: wfv1.NodeFailed, Message: "received non-2xx response code: 404"})

	newWf, _, err := FormulateRetryWorkflow(ctx, wf, false, "", nil)
	require.NoError(t, err)
	for _, n := range newWf.Status.Nodes {
		assert.False(t, strings.HasPrefix(n.Name, name+".onExit"), "exit handler node %s carried over with phase %s", n.Name, n.Phase)
	}
	if main, ok := newWf.Status.Nodes[wf.NodeID(name)]; ok {
		assert.False(t, main.Fulfilled(), "the failed HTTP node must be reset, got %s", main.Phase)
	}
}
