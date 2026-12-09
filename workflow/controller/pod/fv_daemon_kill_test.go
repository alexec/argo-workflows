//go:build fv

package pod

import (
	"testing"
	"time"

	"github.com/stretchr/testify/require"
	apiv1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes/fake"
	"k8s.io/client-go/rest"
	"k8s.io/client-go/util/workqueue"

	"github.com/argoproj/argo-workflows/v4/config"
	"github.com/argoproj/argo-workflows/v4/util/logging"
)

// #14544: the controller stops a daemon pod with SIGTERM, then with SIGKILL after the grace
// period. Both signals go to PID 1 of the container, from a process in the same PID namespace
// (`argoexec kill 9 1`, `kill -9 1`; workflow/signal/signal.go). The kernel does not deliver
// SIGKILL to the init process of a PID namespace from inside that namespace, so a daemon that
// ignores SIGTERM stays Running. After the SIGKILL step, the controller must end the pod through
// the API server, so that the kubelet kills it (DaemonKillFinal in hack/fv/tla/hooks/DaemonKill.tla).
func TestFVDaemonIgnoringSigtermIsDeleted(t *testing.T) {
	ctx := logging.TestContext(t.Context())
	queue := workqueue.NewTypedRateLimitingQueue(workqueue.NewTypedItemExponentialFailureRateLimiter[string](time.Millisecond, time.Millisecond))
	defer queue.ShutDown()
	client := fake.NewClientset()
	pod := &apiv1.Pod{
		ObjectMeta: metav1.ObjectMeta{Name: "daemon", Namespace: "ns"},
		Status: apiv1.PodStatus{
			Phase: apiv1.PodRunning,
			ContainerStatuses: []apiv1.ContainerStatus{{
				Name:  "main",
				State: apiv1.ContainerState{Running: &apiv1.ContainerStateRunning{}},
			}},
		},
	}
	_, err := client.CoreV1().Pods("ns").Create(ctx, pod, metav1.CreateOptions{})
	require.NoError(t, err)
	inf := newInformer(client, new(""), new("ns"))
	require.NoError(t, inf.GetIndexer().Add(pod))
	c := &Controller{
		config:        &config.Config{},
		restConfig:    &rest.Config{Host: "http://127.0.0.1:1"},
		kubeclientset: client,
		podInformer:   inf,
		workqueue:     queue,
		log:           logging.RequireLoggerFromContext(ctx),
	}

	c.TerminateContainers(ctx, "ns", "daemon") // killDaemonedChildren
	require.True(t, c.processNextPodCleanupItem(ctx), "SIGTERM step")
	require.True(t, c.TestingCleanupQueued("ns/daemon/killContainers"), "SIGKILL step must follow the grace period")

	// the grace period ends: run the SIGKILL step
	c.addPodCleanup("ns/daemon/killContainers", 0)
	require.True(t, c.processNextPodCleanupItem(ctx), "SIGKILL step")
	require.True(t, c.TestingCleanupQueued("ns/daemon/deletePod"),
		"after SIGKILL to PID 1 (a no-op from inside the PID namespace) the pod must be deleted through the API server")
}
