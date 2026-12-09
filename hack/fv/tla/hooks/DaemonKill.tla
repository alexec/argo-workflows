------------------------------ MODULE DaemonKill ------------------------------
(***************************************************************************)
(* Stop of a daemon pod when its boundary ends (#14544).                   *)
(*                                                                         *)
(* One daemon pod whose process ignores SIGTERM. The controller marks the  *)
(* node Succeeded and queues a SIGTERM; it queues a delayed SIGKILL; both *)
(* signals go to PID 1 of the container through an exec in the container.  *)
(* Line references are to argo-workflows at f75d4576c.                     *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    KILL_WORKS,      \* TRUE: SIGKILL sent to PID 1 from inside its PID namespace ends the container.
                     \* FALSE: the kernel does not deliver it (pid_namespaces(7)); the Go behavior.
    ESCALATE_DELETE, \* TRUE: the fix. After the SIGKILL step the controller deletes the pod (API server).
    ALLOW_RESTART    \* the controller can restart; its work queue is in memory

\* node:  "Daemoned" (Running, daemoned) or "Succeeded" (controller stopped it).
\* term:  TRUE once the SIGTERM step ran.
\* queue: "none" or "kill" (a delayed killContainers entry in the pod cleanup queue).
\* pod:   "Running" or "Gone".
VARIABLES node, term, queue, pod

vars == <<node, term, queue, pod>>

Init == node = "Daemoned" /\ term = FALSE /\ queue = "none" /\ pod = "Running"

\* The boundary ends: killDaemonedChildren marks the node Succeeded, clears Daemoned and queues the
\* terminateContainers cleanup (exec_control.go:114-130, accessors.go:31). The node is then never
\* looked at for daemons again (hasDaemonNodes, operator.go:2847).
BoundaryEnds == /\ node = "Daemoned" /\ node' = "Succeeded" /\ UNCHANGED <<term, queue, pod>>

\* terminateContainers step: SIGTERM, then queue killContainers after the grace period (queue.go:203-211).
\* The daemon process ignores SIGTERM, so the pod stays.
SigTerm == /\ node = "Succeeded" /\ ~term
           /\ term' = TRUE
           /\ queue' = "kill"
           /\ UNCHANGED <<node, pod>>

\* killContainers step (queue.go:212-215): SIGKILL to PID 1; with the fix, a deletePod follows (kubelet kills the pod).
SigKill == /\ queue = "kill"
           /\ queue' = "none"
           /\ pod' = IF pod = "Running" /\ (KILL_WORKS \/ ESCALATE_DELETE) THEN "Gone" ELSE pod
           /\ UNCHANGED <<node, term>>

\* The controller restarts: the cleanup work queue is in memory and is lost (queue.go, workqueue AddAfter).
Restart == /\ ALLOW_RESTART /\ queue = "kill" /\ queue' = "none" /\ UNCHANGED <<node, term, pod>>

Next == BoundaryEnds \/ SigTerm \/ SigKill \/ Restart

Spec == Init /\ [][Next]_vars

TypeOK == /\ node \in {"Daemoned", "Succeeded"} /\ term \in BOOLEAN
          /\ queue \in {"none", "kill"} /\ pod \in {"Running", "Gone"}

\* When the controller has nothing left to do for the daemon, the pod is gone.
NoZombieDaemon == (term /\ queue = "none") => pod = "Gone"
=============================================================================
