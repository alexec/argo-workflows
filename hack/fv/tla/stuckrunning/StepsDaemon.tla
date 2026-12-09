----------------------------- MODULE StepsDaemon -----------------------------
(***************************************************************************)
(* A Steps template whose first group is a daemon with a retryStrategy,    *)
(* and whose second group runs beside the daemon (issue 14878).            *)
(*                                                                         *)
(* Go mapping:                                                             *)
(*   DaemonDies      pod reconciliation records the daemon's pod Failed,   *)
(*                   operator.go (podReconciliation, assessNodeStatus)     *)
(*   Retry           processNodeRetries starts the next attempt, or fails  *)
(*                   the Retry node "No more retries left" at the limit    *)
(*   Reconcile       Engine.assessStepGroups engine.go:323: the template   *)
(*                   is Failed at the first group that failed, whatever    *)
(*                   the later groups do; Engine.finalize engine.go:688    *)
(*   WorkExits       the second group's pod ends (kubelet)                 *)
(*   WorkRecorded    pod reconciliation records it, only while the         *)
(*                   workflow is reconciled: the completed label makes the *)
(*                   informer filter reject the workflow, controller.go:1280 *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    LIMIT,        \* retryStrategy.limit
    WAIT_FOR_LATER_GROUPS \* TRUE: the fix, the template fails when no group runs

VARIABLES
    attempt,    \* daemon attempts started
    daemon,     \* "Running" | "Dead" (the current attempt)
    retryNode,  \* "Running" | "Failed"
    podWork,    \* the work pod: "Running" | "Ended"
    nodeWork,   \* the work node in the status: "Running" | "Done"
    tmpl,       \* the Steps node: "Running" | "Failed" | "Succeeded"
    wf          \* "Running" | "Failed" | "Succeeded"

vars == <<attempt, daemon, retryNode, podWork, nodeWork, tmpl, wf>>

Init ==
    /\ attempt = 1 /\ daemon = "Running" /\ retryNode = "Running"
    /\ podWork = "Running" /\ nodeWork = "Running"
    /\ tmpl = "Running" /\ wf = "Running"

DaemonDies ==
    /\ daemon = "Running" /\ retryNode = "Running"
    /\ daemon' = "Dead"
    /\ UNCHANGED <<attempt, retryNode, podWork, nodeWork, tmpl, wf>>

Retry ==
    /\ daemon = "Dead" /\ retryNode = "Running" /\ wf = "Running"
    /\ IF attempt <= LIMIT
       THEN /\ attempt' = attempt + 1 /\ daemon' = "Running" /\ UNCHANGED retryNode
       ELSE /\ retryNode' = "Failed" /\ UNCHANGED <<attempt, daemon>>
    /\ UNCHANGED <<podWork, nodeWork, tmpl, wf>>

WorkExits ==
    /\ podWork = "Running"
    /\ podWork' = "Ended"
    /\ UNCHANGED <<attempt, daemon, retryNode, nodeWork, tmpl, wf>>

WorkRecorded ==
    /\ wf = "Running" /\ podWork = "Ended" /\ nodeWork = "Running"
    /\ nodeWork' = "Done"
    /\ UNCHANGED <<attempt, daemon, retryNode, podWork, tmpl, wf>>

(* One operate: assess the template, then the workflow *)
Reconcile ==
    /\ wf = "Running"
    /\ LET groupRunning == nodeWork = "Running"
           t == IF retryNode = "Failed"
                THEN IF WAIT_FOR_LATER_GROUPS /\ groupRunning THEN "Running" ELSE "Failed"
                ELSE IF retryNode = "Running" \/ groupRunning THEN "Running" ELSE "Succeeded"
       IN /\ tmpl' = t
          /\ wf' = t
    /\ UNCHANGED <<attempt, daemon, retryNode, podWork, nodeWork>>

Next == DaemonDies \/ Retry \/ WorkExits \/ WorkRecorded \/ Reconcile

Spec == Init /\ [][Next]_vars /\ WF_vars(Retry) /\ WF_vars(WorkRecorded) /\ WF_vars(Reconcile) /\ WF_vars(WorkExits)

TypeOK ==
    /\ attempt \in 1..(LIMIT + 1) /\ daemon \in {"Running", "Dead"} /\ retryNode \in {"Running", "Failed"}
    /\ podWork \in {"Running", "Ended"} /\ nodeWork \in {"Running", "Done"}
    /\ tmpl \in {"Running", "Failed", "Succeeded"} /\ wf \in {"Running", "Failed", "Succeeded"}

(* A finished workflow has no node that is Running in its status. *)
NoRunningNodeInEndedWorkflow == wf # "Running" => nodeWork = "Done"
=============================================================================
