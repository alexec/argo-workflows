------------------------- MODULE TemplateLock -------------------------
(***************************************************************************)
(* Model of template-level locks in workflow/sync and their call sites in  *)
(* workflow/controller (#12039). Each node of a workflow asks for the lock *)
(* of its template (holder key "ns/workflow/nodeID"). All keys of one      *)
(* workflow compete in one queue, and a key passes the front of the queue  *)
(* when it has the same workflow name as the front key.                    *)
(*                                                                         *)
(* One step = one Manager method (they run under sm.lock).                 *)
(*                                                                         *)
(* Go mapping (main at f0cea270d):                                         *)
(*   TryAcquire   sync_manager.go:477 -> prepAcquire :595 (addToQueue on   *)
(*                every lock), tryAcquireImpl :634, prioritySemaphore.     *)
(*                checkAcquire semaphore.go:223 / tryAcquire :255          *)
(*   handleSynchronization operator_template_execution.go:134 (records the *)
(*                first failed lock: markNodeWaitingForLock :3274)         *)
(*   Release      sync_manager.go:741 (handleNodeFulfilled operator.go:2607)*)
(*   ReleaseAll   sync_manager.go:765 (operator.go:629, :861)              *)
(*                                                                         *)
(* Constants switch real behaviour on and off:                             *)
(*   ACQUIRE_REMOVES_FRONT  TRUE: tryAcquire calls pending.pop() (front),  *)
(*                          as in v3.4.7 .. before #16613. FALSE: main.    *)
(*   MULTI_LOCK             TRUE: each template has two locks A and B.     *)
(*   RELEASEALL_ALL_QUEUES  TRUE: the fix; ReleaseAll removes the key of a *)
(*                          waiting node from the queue of every lock.     *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS
    LIMIT,
    ACQUIRE_REMOVES_FRONT,
    MULTI_LOCK,
    RELEASEALL_ALL_QUEUES

WF == {"w1", "w2"}
ND == {"a", "b"}
K == WF \X ND
LOCKS == IF MULTI_LOCK THEN {"A", "B"} ELSE {"A"}
WRank == [w \in WF |-> IF w = "w1" THEN 1 ELSE 2]   \* creation time order
NRank == [n \in ND |-> IF n = "a" THEN 1 ELSE 2]    \* key byte order tie-break
Rank(k) == 10 * WRank[k[1]] + NRank[k[2]]

VARIABLES
    wfPhase,   \* WF -> "running" | "done"
    node,      \* K -> "idle" | "waiting" | "holding" | "done"
    holders,   \* LOCKS -> set of K : lockHolder
    queue,     \* LOCKS -> set of K : pending priority queue
    waitRec    \* K -> set of LOCKS : node.SynchronizationStatus.Waiting

vars == <<wfPhase, node, holders, queue, waitRec>>

Front(q) == CHOOSE k \in q : \A j \in q : Rank(k) <= Rank(j)
\* isSameWorkflowNodeKeys, semaphore.go:205
SameWf(a, b) == a[1] = b[1]

Init ==
    /\ wfPhase = [w \in WF |-> "running"]
    /\ node = [k \in K |-> "idle"]
    /\ holders = [l \in LOCKS |-> {}]
    /\ queue = [l \in LOCKS |-> {}]
    /\ waitRec = [k \in K |-> {}]

\* checkAcquire for key k on lock l, after prepAcquire has added k to the queue.
CanAcquire(l, k, q) ==
    \/ k \in holders[l]                                        \* semaphore.go:230
    \/ /\ SameWf(k, Front(q[l]))                               \* semaphore.go:244-253
       /\ Cardinality(holders[l]) < LIMIT                      \* weighted semaphore, :255

\* operator_template_execution.go:141 TryAcquire for node k.
TryAcquire(k) ==
    /\ wfPhase[k[1]] = "running"
    /\ node[k] \in {"idle", "waiting"}
    /\ LET q1 == [l \in LOCKS |-> IF k \in holders[l] THEN queue[l] ELSE queue[l] \cup {k}]  \* prepAcquire :595
           ok == [l \in LOCKS |-> CanAcquire(l, k, q1)]
           failed == {l \in LOCKS : ~ok[l]}
       IN IF failed = {}
          THEN \* tryAcquireImpl :641 all acquirable: tryAcquire on each lock
               /\ holders' = [l \in LOCKS |-> holders[l] \cup {k}]
               /\ queue' = [l \in LOCKS |->
                      IF k \in holders[l] THEN q1[l]
                      ELSE IF ACQUIRE_REMOVES_FRONT
                           THEN q1[l] \ {Front(q1[l])}       \* semaphore.go:268 (pending.pop)
                           ELSE q1[l] \ {k}]                 \* pending.remove(holderKey)
               /\ node' = [node EXCEPT ![k] = "holding"]
               /\ waitRec' = [waitRec EXCEPT ![k] = {}]       \* markNodeWaitingForLock "" :3288
          ELSE \* not acquirable: failedLockName is the first failed lock (:660)
               /\ holders' = holders
               /\ queue' = q1
               /\ node' = [node EXCEPT ![k] = "waiting"]
               /\ waitRec' = [waitRec EXCEPT ![k] = {IF "A" \in failed THEN "A" ELSE "B"}]
    /\ UNCHANGED wfPhase

\* handleNodeFulfilled operator.go:2607 -> Manager.Release sync_manager.go:741:
\* release and removeFromQueue on every lock of the template.
Complete(k) ==
    /\ node[k] = "holding"
    /\ node' = [node EXCEPT ![k] = "done"]
    /\ holders' = [l \in LOCKS |-> holders[l] \ {k}]
    /\ queue' = [l \in LOCKS |-> queue[l] \ {k}]
    /\ UNCHANGED <<wfPhase, waitRec>>

\* The workflow ends (Terminate, deadline, failure): persistUpdates operator.go:861
\* -> ReleaseAll sync_manager.go:765. Holders come from the status holdings.
\* A waiting node leaves the queue only of the lock its status records
\* (sync_manager.go:828-837), or of every lock with the fix.
Terminate(w) ==
    /\ wfPhase[w] = "running"
    /\ wfPhase' = [wfPhase EXCEPT ![w] = "done"]
    /\ holders' = [l \in LOCKS |-> {k \in holders[l] : k[1] # w}]
    /\ queue' = [l \in LOCKS |->
           {k \in queue[l] :
               ~(k[1] = w /\ node[k] = "waiting"
                 /\ (RELEASEALL_ALL_QUEUES \/ l \in waitRec[k]))}]
    /\ node' = [k \in K |-> IF k[1] = w THEN "done" ELSE node[k]]
    /\ waitRec' = [k \in K |-> IF k[1] = w THEN {} ELSE waitRec[k]]

Next == \/ \E k \in K : TryAcquire(k)
        \/ \E k \in K : Complete(k)
        \/ \E w \in WF : Terminate(w)

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ wfPhase \in [WF -> {"running", "done"}]
    /\ node \in [K -> {"idle", "waiting", "holding", "done"}]
    /\ holders \in [LOCKS -> SUBSET K]
    /\ queue \in [LOCKS -> SUBSET K]

LimitRespected == \A l \in LOCKS : Cardinality(holders[l]) <= LIMIT

\* Every key in a queue is a live waiter for that lock. A key that holds the
\* lock, or belongs to an ended workflow, blocks the queue front for the
\* other workflows although nothing will take it out.
NoStaleQueueEntry == \A l \in LOCKS : \A k \in queue[l] :
    /\ wfPhase[k[1]] = "running"
    /\ node[k] = "waiting"

\* Every waiting node is in the queue of each of its locks, so a release
\* can notify it.
NoLostWaiter == \A k \in K : node[k] = "waiting" =>
    \A l \in LOCKS : k \in queue[l]
=======================================================================
