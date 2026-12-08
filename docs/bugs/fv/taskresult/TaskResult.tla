---------------------------- MODULE TaskResult ----------------------------
(***************************************************************************)
(* One pod node of an Argo workflow, its WorkflowTaskResult, the executor  *)
(* that writes the result, two informers (pods, task results), and the    *)
(* controller's reconcile (taskResultReconciliation + podReconciliation +  *)
(* a downstream task that reads the node's outputs).                       *)
(*                                                                         *)
(* Each action is one Go statement (or one API write) that touches shared  *)
(* state. Line references are to argo-workflows at 2f3bc673f.              *)
(***************************************************************************)
EXTENDS Naturals, TLC

CONSTANTS
    HasAux,          \* pod has a wait/supervisor container (FALSE: resource or data pod, workflowpod_derive.go:417)
    DeclaresOutputs, \* template declares outputs.parameters / required artifacts (gate, operator.go:1849-1861)
    StaleResult,     \* a result with this node ID already exists (deleted same-name workflow, owner GC not done)
    ExecCrash,       \* the executor can be SIGKILLed (OOM) after it wrote the placeholder
    PodDeletable,    \* someone/something can delete the finished pod
    FixTimeout       \* TRUE: the TASK_RESULT_TIMEOUT rescue tests the phase only (as its comment says)

NoResult == [label |-> "none", out |-> "none"]

VARIABLES
    apiResult,   \* the WorkflowTaskResult in the API server
    infResult,   \* the controller's task-result informer copy
    apiPod,      \* pod phase in the API server: Pending, Running, Succeeded, Failed, Deleted
    infPod,      \* the controller's pod informer copy
    aux,         \* aux container (wait) state: running, zero, nonzero, none
    exec,        \* executor pc: start, placeholder, finalized, crashed, exited
    mainOK,      \* main container result
    node,        \* [phase, synced, out] in workflow status
    elapsed,     \* TASK_RESULT_TIMEOUT_DURATION has passed since FinishedAt
    downstream   \* what a dependant saw: "none" (not run), "empty" (no outputs), "old", "new"

vars == <<apiResult, infResult, apiPod, infPod, aux, exec, mainOK, node, elapsed, downstream>>

Init ==
    /\ apiResult = IF StaleResult THEN [label |-> "true", out |-> "old"] ELSE NoResult
    /\ infResult = apiResult
    /\ apiPod = "Running"
    /\ infPod = "Pending"
    /\ aux = IF HasAux THEN "running" ELSE "none"
    /\ exec = "start"
    /\ mainOK \in BOOLEAN
    \* initializeNode sets TaskResultSynced = true (operator.go:3073-3075)
    /\ node = [phase |-> "Pending", synced |-> TRUE, out |-> "none"]
    /\ elapsed = FALSE
    /\ downstream = "none"

----------------------------------------------------------------------------
(* Executor: sink.go                                                        *)

\* InitializeOutput -> Start -> upsert(NodeResult{}, nil) (sink.go:113, 289-307).
\* create; on AlreadyExists, merge-patch with no labels: label and outputs kept.
ExecStart ==
    /\ exec = "start"
    /\ apiResult' = IF apiResult = NoResult
                      THEN [label |-> "false", out |-> "none"]
                      ELSE apiResult
    /\ exec' = "placeholder"
    /\ UNCHANGED <<infResult, apiPod, infPod, aux, mainOK, node, elapsed, downstream>>

\* Finalize: upsert(final, report-outputs-completed=true) (sink.go:165-191).
ExecFinalize ==
    /\ exec = "placeholder"
    /\ apiResult' = [label |-> "true", out |-> "new"]
    /\ exec' = "finalized"
    /\ UNCHANGED <<infResult, apiPod, infPod, aux, mainOK, node, elapsed, downstream>>

\* The process that writes the result exits; kubelet then sets the pod phase.
ExecExit ==
    /\ exec = "finalized"
    /\ exec' = "exited"
    /\ aux' = IF HasAux THEN "zero" ELSE "none"
    /\ apiPod' = IF mainOK THEN "Succeeded" ELSE "Failed"
    /\ UNCHANGED <<apiResult, infResult, infPod, mainOK, node, elapsed, downstream>>

\* OOM kill / SIGKILL after the placeholder, before Finalize.
\* With an aux container, the aux container exits non-zero (137).
\* Without one (resource pod), main IS the executor: main exits 137, pod Failed.
ExecCrash_ ==
    /\ ExecCrash
    /\ exec = "placeholder"
    /\ exec' = "crashed"
    /\ aux' = IF HasAux THEN "nonzero" ELSE "none"
    \* restartPolicy Never: any container exiting non-zero fails the pod
    /\ apiPod' = "Failed"
    /\ UNCHANGED <<apiResult, infResult, infPod, mainOK, node, elapsed, downstream>>

DeletePod ==
    /\ PodDeletable
    /\ apiPod \in {"Succeeded", "Failed"}
    \* A Pending node with no pod is submitted again (operator.go:1392-1394,
    \* executeContainer makes a new pod); that re-run is not modelled.
    /\ node.phase /= "Pending"
    /\ apiPod' = "Deleted"
    /\ UNCHANGED <<apiResult, infResult, infPod, aux, exec, mainOK, node, elapsed, downstream>>

----------------------------------------------------------------------------
(* Informers: each delivers the latest object, at any time (independent).  *)

SyncPodInformer ==
    /\ infPod /= apiPod
    /\ infPod' = apiPod
    /\ UNCHANGED <<apiResult, infResult, apiPod, aux, exec, mainOK, node, elapsed, downstream>>

SyncResultInformer ==
    /\ infResult /= apiResult
    /\ infResult' = apiResult
    /\ UNCHANGED <<apiResult, apiPod, infPod, aux, exec, mainOK, node, elapsed, downstream>>

TimePasses ==
    /\ ~elapsed
    /\ node.phase \in {"Succeeded", "Failed", "Error"}
    /\ elapsed' = TRUE
    /\ UNCHANGED <<apiResult, infResult, apiPod, infPod, aux, exec, mainOK, node, downstream>>

----------------------------------------------------------------------------
(* Controller                                                              *)

Completed(p) == p \in {"Succeeded", "Failed", "Error"}
\* NodeStatus.Completed (workflow_types.go:2682-2688): phase AND synced
NodeCompleted(n) == Completed(n.phase) /\ n.synced
\* NodeStatus.Fulfilled for a non-daemon pod node (workflow_types.go:2741-2747)
Fulfilled(n) == Completed(n.phase) /\ n.synced

\* taskResultReconciliation (taskresult.go:189-256), for this one result.
TR(n) ==
    IF infResult = NoResult THEN n ELSE
    LET n1 == IF infResult.label = "true" THEN [n EXCEPT !.synced = TRUE]    \* :211 MarkTaskResultComplete
              ELSE [n EXCEPT !.synced = FALSE]                               \* :214 MarkTaskResultIncomplete
        \* :225 `label == "false" && old.Completed()` (old read after :214)
        rescue == infResult.label = "false"
                  /\ IF FixTimeout THEN Completed(n1.phase) ELSE NodeCompleted(n1)
                  /\ elapsed
        n2 == IF rescue THEN [n1 EXCEPT !.synced = TRUE] ELSE n1             \* :236
        n3 == IF infResult.out /= "none" THEN [n2 EXCEPT !.out = infResult.out] ELSE n2  \* :238-245
    IN n3

\* assessNodeStatus + podReconciliation for this pod (operator.go:1287-1408, 1599-1900).
PR(n) ==
    CASE infPod \in {"Pending"} -> n
      [] infPod = "Running" -> IF n.phase = "Pending" THEN [n EXCEPT !.phase = "Running"] ELSE n
      [] infPod \in {"Succeeded", "Failed"} ->
            LET p0 == IF infPod = "Succeeded" THEN "Succeeded" ELSE "Failed"
                \* :1791 aux still running and pod not Failed: keep phase.
                \* (the informer pod carries the aux state of the same pod object)
                p1 == IF HasAux /\ aux = "running" /\ p0 /= "Failed" THEN n.phase ELSE p0
                \* :1795-1803 aux exited non-zero: mark result complete
                s1 == IF HasAux /\ aux = "nonzero" THEN TRUE ELSE n.synced
                \* :1849-1861 declared outputs gate (ExitCode makes Outputs non-nil)
                p2 == IF DeclaresOutputs /\ p1 = "Succeeded" /\ n.out = "none" THEN n.phase ELSE p1
            IN
            \* :1330 Succeeded with incomplete result: node not stored this round
            IF p2 = "Succeeded" /\ ~s1 THEN [n EXCEPT !.synced = s1]
            ELSE [n EXCEPT !.phase = p2, !.synced = s1]
      [] infPod = "Deleted" ->
            \* :1380-1407 missing pod: markNodeError unless fulfilled / pending
            IF Fulfilled(n) \/ n.phase = "Pending" THEN n
            ELSE [n EXCEPT !.phase = "Error",
                           \* markNodePhase :3137 synced=true only if not Running
                           !.synced = IF n.phase /= "Running" THEN TRUE ELSE n.synced]

Reconcile ==
    /\ LET n1 == TR(node)
           n2 == PR(n1)
       IN /\ node' = n2
          \* the engine dispatches a dependant once the node is fulfilled and Succeeded
          /\ downstream' = IF downstream = "none" /\ Fulfilled(n2) /\ n2.phase = "Succeeded"
                             THEN (IF n2.out = "none" THEN "empty" ELSE n2.out)
                             ELSE downstream
    /\ UNCHANGED <<apiResult, infResult, apiPod, infPod, aux, exec, mainOK, elapsed>>

Next ==
    \/ ExecStart \/ ExecFinalize \/ ExecExit \/ ExecCrash_ \/ DeletePod
    \/ SyncPodInformer \/ SyncResultInformer \/ TimePasses \/ Reconcile

Spec == Init /\ [][Next]_vars
        /\ WF_vars(ExecStart) /\ WF_vars(ExecFinalize) /\ WF_vars(ExecExit)
        /\ WF_vars(SyncPodInformer) /\ WF_vars(SyncResultInformer)
        /\ WF_vars(TimePasses) /\ WF_vars(Reconcile)

----------------------------------------------------------------------------
(* Properties                                                              *)

TypeOK ==
    /\ node.phase \in {"Pending", "Running", "Succeeded", "Failed", "Error"}
    /\ node.synced \in BOOLEAN

\* A dependant that ran after a successful main saw this run's outputs.
DependantSeesOutputs ==
    (downstream /= "none" /\ mainOK /\ exec = "exited") => downstream = "new"

\* A dependant never reads outputs of another workflow's run.
NoStaleOutputs == downstream /= "old"

\* The node never holds outputs of another run.
NodeNeverStale == node.out /= "old" \/ ~StaleResult

\* Once the pod has finished or gone, the node is eventually fulfilled
\* (the workflow can complete: TaskResultsInProgress is false).
EventuallyFulfilled == <>[](Fulfilled(node) \/ apiPod \in {"Running", "Pending"})

=============================================================================
