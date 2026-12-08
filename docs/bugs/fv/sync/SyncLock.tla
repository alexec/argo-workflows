---------------------------- MODULE SyncLock ----------------------------
(***************************************************************************)
(* Model of one workflow-level lock in workflow/sync (Manager +            *)
(* prioritySemaphore / databaseSemaphore) and its call sites in            *)
(* workflow/controller (operator.go).                                       *)
(*                                                                         *)
(* One step = one reconcile of one workflow, or one goroutine pass.        *)
(* Every Manager method runs under sm.lock, so each is one atomic step.    *)
(*                                                                         *)
(* Go mapping:                                                             *)
(*   TryAcquire   sync_manager.go:477 (prepAcquire :595, tryAcquireImpl    *)
(*                :634, checkAcquire semaphore.go:223 / database_          *)
(*                semaphore.go:248, LockWaiting workflow_types.go:4348/4467)*)
(*   ReleaseAll   sync_manager.go:765                                      *)
(*   CheckWorkflowExistence sync_manager.go:121                            *)
(*   Initialize   sync_manager.go:415 (controller.go:648 lists Running)    *)
(*   terminate while pending: operator.go:627 releaseLocksForPending...    *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets, Sequences, TLC

CONSTANTS
    SCENARIO,      \* "distinct" / "distinct4": three / four names in one namespace; "collision": team-a/deploy, team-b/deploy, team-a/other
    LIMIT,         \* lock limit (1 = mutex)
    IS_MUTEX,      \* TRUE: status is MutexStatus (LockWaiting skips empty holders)
    SAME_WF_NAME_ONLY, \* TRUE: isSameWorkflowNodeKeys compares only the name (as Go)
    MUTEX_WAITING_NEEDS_HOLDER, \* TRUE: MutexStatus.LockWaiting returns early on no holders (as Go)
    ALLOW_RESTART  \* TRUE: model controller restart (Initialize)

WF == IF SCENARIO = "distinct4" THEN {"a", "b", "c", "d"} ELSE {"a", "b", "c"}
NS == IF SCENARIO # "collision" THEN [w \in WF |-> "ns1"]
      ELSE [w \in WF |-> IF w = "b" THEN "team-b" ELSE "team-a"]
NAME == IF SCENARIO # "collision" THEN [w \in WF |-> w]
        ELSE [w \in WF |-> IF w = "c" THEN "other" ELSE "deploy"]

VARIABLES
    phase,      \* WF -> "none" | "pending" | "running" | "done" | "deleted"
    ctime,      \* WF -> creation order (0 = not created)
    clock,
    holders,    \* in-memory lockHolder set
    queue,      \* in-memory pending set (ordered by ctime)
    stHolding,  \* WF -> BOOLEAN : status.synchronization.*.holding records the lock
    stWaiting,  \* WF -> BOOLEAN : status.synchronization.*.waiting records the lock
    jumped      \* history: TRUE once a workflow acquired while another wf was at the queue front

vars == <<phase, ctime, clock, holders, queue, stHolding, stWaiting, jumped>>

Key(w) == <<NS[w], NAME[w]>>

\* isSameWorkflowNodeKeys, semaphore.go:205
SameWf(a, b) == IF SAME_WF_NAME_ONLY THEN NAME[a] = NAME[b] ELSE a = b

\* priority queue front: all priorities equal, so earliest creation first (queueLess)
Front == CHOOSE w \in queue : \A v \in queue : ctime[w] <= ctime[v]

Init ==
    /\ phase = [w \in WF |-> "none"]
    /\ ctime = [w \in WF |-> 0]
    /\ clock = 1
    /\ holders = {}
    /\ queue = {}
    /\ stHolding = [w \in WF |-> FALSE]
    /\ stWaiting = [w \in WF |-> FALSE]
    /\ jumped = FALSE

Create(w) ==
    /\ phase[w] = "none"
    /\ phase' = [phase EXCEPT ![w] = "pending"]
    /\ ctime' = [ctime EXCEPT ![w] = clock]
    /\ clock' = clock + 1
    /\ UNCHANGED <<holders, queue, stHolding, stWaiting, jumped>>

\* operator.go:310 TryAcquire for a workflow-level lock; on success the workflow
\* goes on to run (markWorkflowRunning operator.go:364).
TryAcquire(w) ==
    /\ phase[w] \in {"pending", "running"}
    /\ LET q1 == IF w \in holders THEN queue ELSE queue \cup {w}        \* addToQueue semaphore.go:159
           already == w \in holders                                     \* semaphore.go:230
           f == CHOOSE x \in q1 : \A v \in q1 : ctime[x] <= ctime[v]
           atFront == SameWf(w, f)                                      \* semaphore.go:244-253
           can == ~already /\ atFront /\ Cardinality(holders) < LIMIT  \* semaphore.go:255
       IN
       IF already THEN UNCHANGED vars
       ELSE IF can THEN
            /\ holders' = holders \cup {w}                              \* acquire :181
            /\ queue' = q1 \ {w}                                        \* pending.remove :275
            /\ stHolding' = [stHolding EXCEPT ![w] = TRUE]              \* LockAcquired
            /\ phase' = [phase EXCEPT ![w] = "running"]
            /\ jumped' = (jumped \/ f # w)
            /\ UNCHANGED <<ctime, clock, stWaiting>>
       ELSE
            /\ queue' = q1
            \* LockWaiting: MutexStatus returns false when there is no holder (workflow_types.go:4468)
            /\ stWaiting' = IF IS_MUTEX /\ MUTEX_WAITING_NEEDS_HOLDER /\ holders = {}
                            THEN stWaiting
                            ELSE [stWaiting EXCEPT ![w] = TRUE]
            /\ UNCHANGED <<phase, ctime, clock, holders, stHolding, jumped>>

\* ReleaseAll, sync_manager.go:765: releases recorded holds, removes the
\* workflow-level key from the queues of recorded waits, clears status.
ReleaseAll(w) ==
    /\ holders' = IF stHolding[w] THEN holders \ {w} ELSE holders
    /\ queue' = IF stWaiting[w] THEN queue \ {w} ELSE queue
    /\ stHolding' = [stHolding EXCEPT ![w] = FALSE]
    /\ stWaiting' = [stWaiting EXCEPT ![w] = FALSE]

\* A running workflow ends; persistUpdates calls ReleaseAll (operator.go:861).
Finish(w) ==
    /\ phase[w] = "running"
    /\ ReleaseAll(w)
    /\ phase' = [phase EXCEPT ![w] = "done"]
    /\ UNCHANGED <<ctime, clock, jumped>>

\* argo terminate on a Pending workflow. One reconcile: TryAcquire runs and
\* fails (operator.go:310; prepAcquire adds the key to the queue again and
\* LockWaiting runs), then releaseLocksForPendingShuttingdownWfs calls
\* ReleaseAll (operator.go:627-629) and marks the workflow Failed.
TerminatePending(w) ==
    /\ phase[w] = "pending"
    /\ w \notin holders
    /\ LET q1 == queue \cup {w}
           f == CHOOSE x \in q1 : \A v \in q1 : ctime[x] <= ctime[v]
           can == SameWf(w, f) /\ Cardinality(holders) < LIMIT
           sw == IF IS_MUTEX /\ MUTEX_WAITING_NEEDS_HOLDER /\ holders = {}
                 THEN stWaiting[w] ELSE TRUE
       IN /\ ~can
          /\ queue' = IF sw THEN q1 \ {w} ELSE q1
          /\ holders' = IF stHolding[w] THEN holders \ {w} ELSE holders
          /\ stHolding' = [stHolding EXCEPT ![w] = FALSE]
          /\ stWaiting' = [stWaiting EXCEPT ![w] = FALSE]
    /\ phase' = [phase EXCEPT ![w] = "done"]
    /\ UNCHANGED <<ctime, clock, jumped>>

\* A completed workflow is deleted (TTL, GC, or by a user).
Delete(w) ==
    /\ phase[w] = "done"
    /\ phase' = [phase EXCEPT ![w] = "deleted"]
    /\ UNCHANGED <<ctime, clock, holders, queue, stHolding, stWaiting, jumped>>

\* CheckWorkflowExistence, sync_manager.go:121: drops keys of deleted workflows.
CheckExistence ==
    /\ \E w \in holders \cup queue : phase[w] = "deleted"
    /\ holders' = {w \in holders : phase[w] # "deleted"}
    /\ queue' = {w \in queue : phase[w] # "deleted"}
    /\ UNCHANGED <<phase, ctime, clock, stHolding, stWaiting, jumped>>

\* Controller restart: in-memory state lost; Initialize (sync_manager.go:415)
\* rebuilds holders from workflows listed with phase=Running (controller.go:648).
Restart ==
    /\ ALLOW_RESTART
    /\ holders' = {w \in WF : phase[w] = "running" /\ stHolding[w]}
    /\ queue' = {}
    /\ UNCHANGED <<phase, ctime, clock, stHolding, stWaiting, jumped>>

Next ==
    \/ \E w \in WF : Create(w) \/ TryAcquire(w) \/ Finish(w) \/ TerminatePending(w) \/ Delete(w)
    \/ CheckExistence
    \/ Restart

Fairness ==
    /\ \A w \in WF : WF_vars(TryAcquire(w)) /\ WF_vars(Finish(w))

Spec == Init /\ [][Next]_vars

\* Liveness spec: no deletion (completed workflows are kept, the default with no TTL)
NextNoDelete ==
    \/ \E w \in WF : Create(w) \/ TryAcquire(w) \/ Finish(w) \/ TerminatePending(w)
    \/ CheckExistence
    \/ Restart
LiveSpec == Init /\ [][NextNoDelete]_vars /\ Fairness

----------------------------------------------------------------------------
\* Properties

TypeOK ==
    /\ holders \subseteq WF
    /\ queue \subseteq WF

\* holders never exceed the limit (mutual exclusion when LIMIT = 1)
LimitRespected == Cardinality(holders) <= LIMIT

\* every running workflow is represented in the in-memory lock
RunningIsHeld == \A w \in WF : phase[w] = "running" => w \in holders

\* no completed workflow stays in the queue or holds the lock
NoStaleQueueEntry == \A w \in queue : phase[w] \in {"pending", "deleted"}
NoStaleHolder == \A w \in holders : phase[w] \in {"running", "deleted"}

\* priority order: a workflow acquires only from the front of the queue
NoQueueJump == ~jumped

\* every pending workflow eventually runs
EventuallyRuns == \A w \in WF : (phase[w] = "pending") ~> (phase[w] # "pending")
=============================================================================
