------------------------------ MODULE Throttler ------------------------------
(***************************************************************************)
(* Model of the workflow parallelism throttler (workflow/sync/             *)
(* multi_throttler.go) and the places where the controller calls it.       *)
(*                                                                         *)
(* One step = one throttler method (it holds m.lock) or one reconcile.     *)
(*                                                                         *)
(* Go mapping:                                                             *)
(*   Add        multi_throttler.go:117, from the informer Add and Update   *)
(*              handlers controller.go:1445 and :1464                      *)
(*   Admit      multi_throttler.go:137, from processNextItem               *)
(*              controller.go:1142                                         *)
(*   Remove     multi_throttler.go:149, from the deferred call in          *)
(*              processNextItem controller.go:1161-1166 and from the       *)
(*              informer Delete handler controller.go:1493                 *)
(*   Qt         queueThrottled multi_throttler.go:204 (admits at most one) *)
(*   Reconcile  processNextItem controller.go:1105-1190                    *)
(*   informer filter reconciliationNeeded controller.go:1280               *)
(*                                                                         *)
(* A completed workflow with the artifact GC finalizer still passes the    *)
(* informer filter (reconciliationNeeded is true), so no Delete event      *)
(* comes until the user deletes it.                                        *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    KEYS,          \* workflow keys
    LIMIT,         \* Config.Parallelism
    RUNNING_BYPASS,\* TRUE: a Running workflow is never postponed (controller.go:1142, #14123)
    DROP,          \* TRUE: a Running workflow can lose its slot (archive failure, controller.go:1161)
    GC_FINALIZER,  \* TRUE: a workflow can end with the artifact GC finalizer (OnWorkflowDeletion)
    GC_REMOVE,     \* TRUE: the fix: processNextItem removes an ended workflow whatever its finalizers
    USER_DELETES   \* TRUE: a user can delete an ended workflow that has the finalizer

VARIABLES
    phase,    \* key -> "None" | "Pending" | "Running" | "Done"
    fin,      \* key -> the workflow keeps the artifact GC finalizer
    running,  \* throttler.running
    pending,  \* throttler.pending
    queued    \* keys in the workflow work queue

vars == <<phase, fin, running, pending, queued>>

(* queueThrottled: admit one pending key if there is room. *)
Qt(run, pend, que) ==
    IF Cardinality(run) < LIMIT /\ pend # {}
    THEN LET k == CHOOSE x \in pend : TRUE
         IN [run |-> run \cup {k}, pend |-> pend \ {k}, que |-> que \cup {k}]
    ELSE [run |-> run, pend |-> pend, que |-> que]

TypeOK ==
    /\ phase \in [KEYS -> {"None", "Pending", "Running", "Done"}]
    /\ fin \in [KEYS -> BOOLEAN]
    /\ running \subseteq KEYS /\ pending \subseteq KEYS /\ queued \subseteq KEYS

Init ==
    /\ phase = [k \in KEYS |-> "None"]
    /\ fin = [k \in KEYS |-> FALSE]
    /\ running = {} /\ pending = {} /\ queued = {}

(* A user creates a workflow: informer Add. controller.go:1445 *)
Create(k) ==
    /\ phase[k] = "None"
    /\ phase' = [phase EXCEPT ![k] = "Pending"]
    /\ LET p == IF k \in running THEN pending ELSE pending \cup {k}
           r == Qt(running, p, queued \cup {k})
       IN /\ running' = r.run /\ pending' = r.pend /\ queued' = r.que
    /\ UNCHANGED fin

(* Informer Update of a Running workflow: Add. controller.go:1464 *)
Update(k) ==
    /\ phase[k] = "Running"
    /\ LET p == IF k \in running THEN pending ELSE pending \cup {k}
           r == Qt(running, p, queued \cup {k})
       IN /\ running' = r.run /\ pending' = r.pend /\ queued' = r.que
    /\ UNCHANGED <<phase, fin>>

(* A Running workflow is removed from the throttler (the archive path,    *)
(* controller.go:1161 with a failed persist). Remove then Qt.             *)
Drop(k) ==
    /\ DROP /\ phase[k] = "Running" /\ k \in running
    /\ LET r == Qt(running \ {k}, pending \ {k}, queued)
       IN /\ running' = r.run /\ pending' = r.pend /\ queued' = r.que
    /\ UNCHANGED <<phase, fin>>

(* processNextItem. controller.go:1105-1190 *)
Reconcile(k) ==
    /\ k \in queued
    /\ phase[k] \in {"Pending", "Running"}
    /\ LET adm == k \in running
           q0  == queued \ {k}
           post == ~adm /\ (phase[k] = "Pending" \/ ~RUNNING_BYPASS)
       IN IF post
          THEN \* postponed: Admit ran queueThrottled. controller.go:1142
               LET r == Qt(running, pending, q0)
               IN /\ running' = r.run /\ pending' = r.pend /\ queued' = r.que
                  /\ UNCHANGED <<phase, fin>>
          ELSE \* operate. The workflow starts, or goes on, or ends.
               \/ /\ phase[k] = "Pending"
                  /\ phase' = [phase EXCEPT ![k] = "Running"]
                  /\ queued' = q0 \cup {k}
                  /\ UNCHANGED <<fin, running, pending>>
               \/ /\ phase[k] = "Running"
                  /\ queued' = q0 \cup {k}
                  /\ UNCHANGED <<phase, fin, running, pending>>
               \/ /\ phase[k] = "Running"
                  /\ phase' = [phase EXCEPT ![k] = "Done"]
                  /\ \E f \in (IF GC_FINALIZER THEN BOOLEAN ELSE {FALSE}) :
                        /\ fin' = [fin EXCEPT ![k] = f]
                        \* deferred Remove only if !reconciliationNeeded. controller.go:1161
                        /\ IF ~f \/ GC_REMOVE
                           THEN LET r == Qt(running \ {k}, pending \ {k}, q0)
                                IN /\ running' = r.run /\ pending' = r.pend /\ queued' = r.que
                           ELSE /\ UNCHANGED <<running, pending>> /\ queued' = q0

(* The user deletes an ended workflow that has the finalizer: informer    *)
(* Delete handler. controller.go:1493                                      *)
UserDelete(k) ==
    /\ USER_DELETES /\ phase[k] = "Done" /\ fin[k]
    /\ fin' = [fin EXCEPT ![k] = FALSE]
    /\ LET r == Qt(running \ {k}, pending \ {k}, queued)
       IN /\ running' = r.run /\ pending' = r.pend /\ queued' = r.que
    /\ UNCHANGED phase

Next == \E k \in KEYS : Create(k) \/ Update(k) \/ Drop(k) \/ Reconcile(k) \/ UserDelete(k)

Spec == Init /\ [][Next]_vars
        /\ \A k \in KEYS : WF_vars(Reconcile(k)) /\ WF_vars(UserDelete(k)) /\ WF_vars(Create(k))

(* Invariant: slots are not more than the limit (only the Running bypass can pass it) *)
LimitRespected == Cardinality(running) <= LIMIT

(* A pending workflow is eventually started. *)
EventuallyStarted == \A k \in KEYS : (phase[k] = "Pending") ~> (phase[k] \in {"Running", "Done"})

(* A Running workflow eventually ends. *)
EventuallyDone == \A k \in KEYS : (phase[k] = "Running") ~> (phase[k] = "Done")
=============================================================================
