------------------------------ MODULE PodGC ------------------------------
(***************************************************************************)
(* Model of pod GC with the strategy OnPodCompletion (#11588): the pod     *)
(* cleanup queue (in memory), the workflow reconcile that fills it, the    *)
(* pod informer events, and a controller restart.                          *)
(*                                                                         *)
(* One workflow with one pod. Go mapping (main at f0cea270d):              *)
(*   Persist      operator.go:872 wfClient.Update (node Fulfilled, the     *)
(*                workflow gets completed=true, so the workflow informer   *)
(*                handler no longer enqueues it: controller.go:1436,       *)
(*                processNextItem :1116)                                   *)
(*   QueuePods    operator.go:926 -> pod_cleanup.go:24 queuePodsForCleanup *)
(*                -> pod/cleanup.go:15 EnactAnyPodCleanup -> pod/queue.go  *)
(*                addPodCleanup (in-memory cleanupRequests + workqueue)    *)
(*   RunCleanup   pod/queue.go:130 processNextPodCleanupItem: deletePod;   *)
(*                an error is retried only if transient or conflict (:196) *)
(*   Restart      the controller process starts again: the cleanup queue   *)
(*                is empty; every pod in the informer gets an Add event    *)
(*   HandlePodEvent pod/controller.go:197 commonPodEvent: an action only   *)
(*                for a deleting pod or an orphaned pod (workflow gone)    *)
(*                                                                         *)
(* Constants:                                                              *)
(*   ALLOW_RESTART       the controller can restart at any step            *)
(*   ALLOW_DELETE_ERROR  the delete can fail with a server error (HTTP 500)*)
(*                       that is not transient, and not a conflict         *)
(*   RETRY_SERVER_ERROR  TRUE: the fix; such an error is retried. FALSE:   *)
(*                       the request is dropped (as Go)                    *)
(*   EVENT_GC_COMPLETED  TRUE: the fix; commonPodEvent queues a deletePod  *)
(*                       for a finished pod of a completed workflow        *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS ALLOW_RESTART, ALLOW_DELETE_ERROR, EVENT_GC_COMPLETED, RETRY_SERVER_ERROR

VARIABLES
    wfPhase,    \* "running" | "completed" (label completed=true persisted)
    podPhase,   \* "running" | "finished" | "deleted"
    needQueue,  \* TRUE between Update and queuePodsForCleanup in one reconcile
    queue,      \* TRUE: a deletePod request is in cleanupRequests
    podEvent    \* TRUE: an informer event for the pod has not been handled

vars == <<wfPhase, podPhase, needQueue, queue, podEvent>>

Init ==
    /\ wfPhase = "running"
    /\ podPhase = "running"
    /\ needQueue = FALSE
    /\ queue = FALSE
    /\ podEvent = FALSE

PodFinishes ==
    /\ podPhase = "running"
    /\ podPhase' = "finished"
    /\ podEvent' = TRUE          \* significant pod update: callBack and commonPodEvent
    /\ UNCHANGED <<wfPhase, needQueue, queue>>

\* The reconcile sees the finished pod, the workflow ends, Update succeeds.
Persist ==
    /\ wfPhase = "running"
    /\ podPhase = "finished"
    /\ wfPhase' = "completed"
    /\ needQueue' = TRUE
    /\ UNCHANGED <<podPhase, queue, podEvent>>

QueuePods ==
    /\ needQueue
    /\ needQueue' = FALSE
    /\ queue' = TRUE
    /\ UNCHANGED <<wfPhase, podPhase, podEvent>>

RunCleanup ==
    /\ queue
    /\ \/ /\ podPhase' = "deleted"
          /\ queue' = FALSE
       \/ /\ ALLOW_DELETE_ERROR
          /\ podPhase' = podPhase
          /\ queue' = RETRY_SERVER_ERROR  \* pod/queue.go:196 retries only transient errors and conflicts
    /\ UNCHANGED <<wfPhase, needQueue, podEvent>>

HandlePodEvent ==
    /\ podEvent
    /\ podEvent' = FALSE
    /\ IF EVENT_GC_COMPLETED /\ wfPhase = "completed" /\ podPhase = "finished"
       THEN queue' = TRUE
       ELSE queue' = queue
    /\ UNCHANGED <<wfPhase, podPhase, needQueue>>

Restart ==
    /\ ALLOW_RESTART
    /\ queue' = FALSE
    /\ needQueue' = FALSE
    /\ podEvent' = (podPhase \in {"running", "finished"})
    /\ UNCHANGED <<wfPhase, podPhase>>

Next == PodFinishes \/ Persist \/ QueuePods \/ RunCleanup \/ HandlePodEvent \/ Restart

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ wfPhase \in {"running", "completed"}
    /\ podPhase \in {"running", "finished", "deleted"}
    /\ needQueue \in BOOLEAN /\ queue \in BOOLEAN /\ podEvent \in BOOLEAN

\* A finished pod of a completed workflow has a cleanup that is queued, about
\* to be queued, or about to be decided by an event. If not, nothing will
\* delete the pod: the workflow is not reconciled again.
NoLeakedPod ==
    ~(podPhase = "finished" /\ wfPhase = "completed"
      /\ ~queue /\ ~needQueue /\ ~podEvent)
=============================================================================
