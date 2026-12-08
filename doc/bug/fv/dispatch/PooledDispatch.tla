---------------------------- MODULE PooledDispatch ----------------------------
(***************************************************************************)
(* The pooled-task protocol of Argo Workflows hot worker pools.            *)
(*                                                                         *)
(* One workflow step with up to two attempts (nodes 1 and 2, the retry).   *)
(* Each node's WorkflowTaskSet and WorkflowTaskResult are named after it.  *)
(* Each step of a process is one API call or one file-protocol write, as   *)
(* in the Go code:                                                         *)
(*   controller  workflow/controller/pooled_*.go, persisted by             *)
(*               persistUpdates (a write can be lost: a crash or a         *)
(*               non-conflict error after the API calls)                  *)
(*   dispatch    workflow/dispatch/protocol.go (Claim, Drop, Interrupt,    *)
(*               Discard, FailOwn)                                         *)
(*   worker      cmd/argoexec/executor/worker.go, workflow/executor/       *)
(*               pooled/source.go, pool.go (RecoverPool), pool_stop.go     *)
(*   main        the `emissary --loop` container (workflow/executor/       *)
(*               poolpod): it keeps running when the worker container      *)
(*               restarts.                                                 *)
(* The controller's caches are taken as up to date; informer lag is not    *)
(* needed for the traces checked here, and the code waits for it.          *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Pods,          \* the pool's worker pods
    OldVersion,    \* node 1 starts enqueued by another controller version
    LostWrite,     \* a workflow status write can be lost
    WorkerCrash,   \* a worker container can crash and restart (main runs on)
    Retry,         \* node 1 has a retry: node 2 runs once node 1 is finished
    MaxUID

Nodes == {1, 2}
NoUID == 0
Phases == {"none", "pending", "running", "ok", "err"}
Ended(ph) == ph \in {"ok", "err"}

VARIABLES
    \* API server
    ts,        \* ts[n]: [uid, ver] of node n's TaskSet, uid = 0 for none
    res,       \* res[n]: node n's result (the claim)
    nextUID,
    \* controller
    pst,       \* the workflow status as persisted
    mem,       \* the status the running reconcile is building
    cpc,       \* "idle" | "busy" | "replace_get" | "replace_create"
    cn,        \* the node a multi-step controller action is on
    \* worker pods
    wpc,       \* worker container's program counter
    wc,        \* the claim the worker holds: [n, uid, tsuid]
    up,        \* worker container running
    restarts,  \* worker container restart count
    main       \* main container: [st, n, tsuid]

vars == <<ts, res, nextUID, pst, mem, cpc, cn, wpc, wc, up, restarts, main>>

NoTS == [uid |-> NoUID, ver |-> "new"]
NoRes == [uid |-> NoUID, tsuid |-> NoUID, pod |-> "none", completed |-> FALSE, interrupted |-> FALSE]
\* A node's status with its ledger (NodeStatus.PooledTask): tsuid = 0 is no ledger.
NoNode == [phase |-> "none", synced |-> TRUE, tsuid |-> NoUID, state |-> "none",
           claim |-> NoUID, pod |-> "none", rc |-> 0, released |-> FALSE]
NoClaim == [n |-> 0, uid |-> NoUID, tsuid |-> NoUID]
MainIdle == [st |-> "idle", n |-> 0, tsuid |-> NoUID]

Init ==
    /\ ts = [n \in Nodes |-> IF OldVersion /\ n = 1 THEN [uid |-> 1, ver |-> "old"] ELSE NoTS]
    /\ res = [n \in Nodes |-> NoRes]
    /\ nextUID = 2
    /\ pst = [n \in Nodes |->
                IF n = 1
                THEN IF OldVersion
                     THEN [NoNode EXCEPT !.phase = "pending", !.synced = FALSE, !.tsuid = 1, !.state = "enq"]
                     ELSE [NoNode EXCEPT !.phase = "pending", !.synced = FALSE]
                ELSE NoNode]
    /\ mem = pst
    /\ cpc = "idle"
    /\ cn = 1
    /\ wpc = [p \in Pods |-> "idle"]
    /\ wc = [p \in Pods |-> NoClaim]
    /\ up = [p \in Pods |-> TRUE]
    /\ restarts = [p \in Pods |-> 0]
    /\ main = [p \in Pods |-> MainIdle]

Fresh == nextUID < MaxUID
Finished(s) == Ended(s.phase) /\ s.synced

-----------------------------------------------------------------------------
(* Controller: a reconcile copies the persisted status, makes API calls and *)
(* changes to its copy, then persists it.                                   *)

CBegin ==
    /\ cpc = "idle"
    /\ mem' = pst
    /\ cpc' = "busy"
    /\ UNCHANGED <<ts, res, nextUID, pst, cn, wpc, wc, up, restarts, main>>

\* persistUpdates, then ackPooledTasks: the TaskSet of a node finished in the
\* persisted status is deleted with its ledger's UID as precondition. A lost
\* write persists nothing and acks nothing.
CPersist ==
    /\ cpc = "busy"
    /\ \/ /\ pst' = mem
          /\ ts' = [n \in Nodes |-> IF Finished(mem[n]) /\ ts[n].uid = mem[n].tsuid /\ mem[n].tsuid # NoUID
                                     THEN NoTS ELSE ts[n]]
       \/ /\ LostWrite
          /\ UNCHANGED <<pst, ts>>
    /\ cpc' = "idle"
    /\ UNCHANGED <<res, nextUID, mem, cn, wpc, wc, up, restarts, main>>

\* executePooled -> Dispatcher.Enqueue for a node with no ledger: create the
\* TaskSet, or adopt the one of its name (pooled_dispatch.go:100, protocol.go:135).
CDispatch(n) ==
    /\ cpc = "busy"
    /\ mem[n].phase = "pending" /\ mem[n].tsuid = NoUID
    /\ IF ts[n].uid = NoUID
       THEN /\ Fresh
            /\ ts' = [ts EXCEPT ![n] = [uid |-> nextUID, ver |-> "new"]]
            /\ mem' = [mem EXCEPT ![n].tsuid = nextUID, ![n].state = "enq"]
            /\ nextUID' = nextUID + 1
       ELSE /\ mem' = [mem EXCEPT ![n].tsuid = ts[n].uid, ![n].state = "enq"]
            /\ UNCHANGED <<ts, nextUID>>
    /\ UNCHANGED <<res, pst, cpc, cn, wpc, wc, up, restarts, main>>

\* replaceOtherVersionTask (pooled_dispatch.go:152): a queued, unclaimed task
\* on another version's TaskSet is dropped: Drop deletes the TaskSet ...
CReplaceDrop(n) ==
    /\ cpc = "busy"
    /\ mem[n].state = "enq" /\ ~mem[n].released /\ ~Ended(mem[n].phase)
    /\ ts[n].uid = mem[n].tsuid /\ ts[n].ver = "old"
    /\ ~(res[n].uid # NoUID /\ res[n].tsuid = mem[n].tsuid)   \* taskSetClaim
    /\ ts' = [ts EXCEPT ![n] = NoTS]
    /\ cpc' = "replace_get" /\ cn' = n
    /\ UNCHANGED <<res, nextUID, pst, mem, wpc, wc, up, restarts, main>>

\* ... then reads the result live (protocol.go:198). With no claim, the
\* ledger is dropped and the node enqueued again in the same reconcile.
\* A claim that raced the drop is interrupted (settleRacedClaim).
CReplaceGet ==
    /\ cpc = "replace_get"
    /\ LET n == cn IN
       IF res[n].uid # NoUID /\ res[n].tsuid = mem[n].tsuid
       THEN \* settleRacedClaim: Interrupt labels the claim, node ends unsynced
            /\ IF res[n].completed
               THEN /\ mem' = [mem EXCEPT ![n].phase = "ok", ![n].synced = TRUE]
                    /\ UNCHANGED res
               ELSE /\ res' = [res EXCEPT ![n].interrupted = TRUE]
                    /\ mem' = [mem EXCEPT ![n].phase = "err", ![n].synced = FALSE,
                                          ![n].state = "interrupted", ![n].claim = res[n].uid,
                                          ![n].pod = res[n].pod, ![n].rc = restarts[res[n].pod]]
            /\ cpc' = "busy"
            /\ UNCHANGED <<ts, nextUID>>
       ELSE /\ mem' = [mem EXCEPT ![n] = [NoNode EXCEPT !.phase = "pending", !.synced = FALSE]]
            /\ cpc' = "replace_create"
            /\ UNCHANGED <<ts, res, nextUID>>
    /\ UNCHANGED <<pst, cn, wpc, wc, up, restarts, main>>

\* executePooled goes on with replaced = TRUE: Enqueue creates the TaskSet.
CReplaceCreate ==
    /\ cpc = "replace_create"
    /\ LET n == cn IN
       /\ ts[n].uid = NoUID /\ Fresh
       /\ ts' = [ts EXCEPT ![n] = [uid |-> nextUID, ver |-> "new"]]
       /\ mem' = [mem EXCEPT ![n].tsuid = nextUID, ![n].state = "enq"]
       /\ nextUID' = nextUID + 1
    /\ cpc' = "busy"
    /\ UNCHANGED <<res, pst, cn, wpc, wc, up, restarts, main>>

\* reconcilePooledResult (pooled_ingest.go:31): a result that doesn't carry
\* the ledger's TaskSet UID is discarded (Dispatcher.Discard).
CDiscard(n) ==
    /\ cpc = "busy"
    /\ res[n].uid # NoUID /\ mem[n].phase # "none" /\ mem[n].tsuid # NoUID
    /\ res[n].tsuid # mem[n].tsuid
    /\ res' = [res EXCEPT ![n] = NoRes]
    /\ UNCHANGED <<ts, nextUID, pst, mem, cpc, cn, wpc, wc, up, restarts, main>>

\* applyPooledResult (pooled_ingest.go:88): a claim with the ledger's TaskSet
\* UID is recorded (claimant pod's restart count with it) and, once
\* completed, ends the node.
CApply(n) ==
    /\ cpc = "busy"
    /\ res[n].uid # NoUID /\ mem[n].tsuid # NoUID /\ res[n].tsuid = mem[n].tsuid
    /\ LET r == res[n] IN
       IF Ended(mem[n].phase)
       THEN /\ r.completed /\ ~mem[n].synced
            /\ mem' = [mem EXCEPT ![n].synced = TRUE]
       ELSE /\ (r.uid # mem[n].claim \/ r.completed)
            /\ LET claimed == IF r.uid # mem[n].claim /\ mem[n].state # "interrupted"
                              THEN [mem[n] EXCEPT !.claim = r.uid, !.pod = r.pod, !.rc = restarts[r.pod],
                                                  !.state = "claimed", !.released = FALSE,
                                                  !.phase = IF r.completed THEN @ ELSE "running"]
                              ELSE mem[n]
               IN mem' = [mem EXCEPT ![n] = IF r.completed
                                             THEN [claimed EXCEPT !.phase = "ok", !.synced = TRUE]
                                             ELSE claimed]
    /\ UNCHANGED <<ts, res, nextUID, pst, cpc, cn, wpc, wc, up, restarts, main>>

\* releasePooledTasks (pooled_claim.go:118): the ledger's claim is gone while
\* the TaskSet is there: the worker released it.
CRelease(n) ==
    /\ cpc = "busy"
    /\ mem[n].state = "claimed" /\ ~Ended(mem[n].phase)
    /\ res[n].uid # mem[n].claim
    /\ ts[n].uid = mem[n].tsuid
    /\ mem' = [mem EXCEPT ![n].state = "enq", ![n].claim = NoUID, ![n].pod = "none",
                          ![n].released = TRUE]
    /\ UNCHANGED <<ts, res, nextUID, pst, cpc, cn, wpc, wc, up, restarts, main>>

\* checkClaimedTask (pooled_liveness.go:64) with claimantGone's restart case
\* (pooled_liveness.go:131): the worker container restarted since the claim
\* and isn't running. endDeadClaim reads the claim live; an incomplete one
\* ends the node Error, task result synced (pooled_liveness.go:259).
CDeadClaim(n) ==
    /\ cpc = "busy"
    /\ mem[n].state = "claimed" /\ ~Ended(mem[n].phase)
    /\ res[n].uid = mem[n].claim
    /\ restarts[mem[n].pod] > mem[n].rc /\ ~up[mem[n].pod]
    /\ ~res[n].completed
    /\ mem' = [mem EXCEPT ![n].phase = "err", ![n].synced = TRUE]
    /\ UNCHANGED <<ts, res, nextUID, pst, cpc, cn, wpc, wc, up, restarts, main>>

\* checkEnqueuedTask -> checkTaskSetLost (pooled_liveness.go:296): no claim
\* on the ledger's TaskSet and the TaskSet isn't cached: the node ends Error.
\* Its grace (from enqueuedAt) is taken as passed.
CTaskSetLost(n) ==
    /\ cpc = "busy"
    /\ mem[n].state = "enq" /\ ~Ended(mem[n].phase) /\ mem[n].tsuid # NoUID
    /\ ~(res[n].uid # NoUID /\ res[n].tsuid = mem[n].tsuid)
    /\ ts[n].uid # mem[n].tsuid
    /\ mem' = [mem EXCEPT ![n].phase = "err", ![n].synced = TRUE]
    /\ UNCHANGED <<ts, res, nextUID, pst, cpc, cn, wpc, wc, up, restarts, main>>

\* The retry node: once node 1 has finished in error, node 2 is created.
CRetry ==
    /\ cpc = "busy" /\ Retry
    /\ Finished(mem[1]) /\ mem[1].phase = "err" /\ mem[2].phase = "none"
    /\ mem' = [mem EXCEPT ![2].phase = "pending", ![2].synced = FALSE]
    /\ UNCHANGED <<ts, res, nextUID, pst, cpc, cn, wpc, wc, up, restarts, main>>

-----------------------------------------------------------------------------
(* Worker container (Source.Next, Consumer.Claim, waitPoolMain, RecoverPool) *)

\* Candidates: a TaskSet with no result.
WCandidate(p) ==
    /\ up[p] /\ wpc[p] = "idle" /\ main[p].st = "idle"
    /\ \E n \in Nodes :
        /\ ts[n].uid # NoUID /\ res[n].uid = NoUID
        /\ wc' = [wc EXCEPT ![p] = [n |-> n, uid |-> NoUID, tsuid |-> ts[n].uid]]
    /\ wpc' = [wpc EXCEPT ![p] = "create"]
    /\ UNCHANGED <<ts, res, nextUID, pst, mem, cpc, cn, up, restarts, main>>

\* Claim: create the result (protocol.go:360). A taken name is a miss.
WCreate(p) ==
    /\ up[p] /\ wpc[p] = "create"
    /\ LET n == wc[p].n IN
       IF res[n].uid = NoUID /\ Fresh
       THEN /\ res' = [res EXCEPT ![n] = [uid |-> nextUID, tsuid |-> wc[p].tsuid, pod |-> p,
                                          completed |-> FALSE, interrupted |-> FALSE]]
            /\ wc' = [wc EXCEPT ![p].uid = nextUID]
            /\ nextUID' = nextUID + 1
            /\ wpc' = [wpc EXCEPT ![p] = "gettask"]
       ELSE /\ wpc' = [wpc EXCEPT ![p] = "idle"]
            /\ wc' = [wc EXCEPT ![p] = NoClaim]
            /\ UNCHANGED <<res, nextUID>>
    /\ UNCHANGED <<ts, pst, mem, cpc, cn, up, restarts, main>>

\* Claim: read the TaskSet live (protocol.go:373); gone or replaced withdraws.
WGetTask(p) ==
    /\ up[p] /\ wpc[p] = "gettask"
    /\ LET n == wc[p].n IN
       IF ts[n].uid = wc[p].tsuid
       THEN /\ wpc' = [wpc EXCEPT ![p] = "offer"]
            /\ UNCHANGED <<res, wc>>
       ELSE /\ res' = IF res[n].uid = wc[p].uid THEN [res EXCEPT ![n] = NoRes] ELSE res
            /\ wpc' = [wpc EXCEPT ![p] = "idle"]
            /\ wc' = [wc EXCEPT ![p] = NoClaim]
    /\ UNCHANGED <<ts, nextUID, pst, mem, cpc, cn, up, restarts, main>>

\* Offer the task to main (poolpod Pool.Offer).
WOffer(p) ==
    /\ up[p] /\ wpc[p] = "offer"
    /\ main' = [main EXCEPT ![p] = [st |-> "offered", n |-> wc[p].n, tsuid |-> wc[p].tsuid]]
    /\ wpc' = [wpc EXCEPT ![p] = "wait"]
    /\ UNCHANGED <<ts, res, nextUID, pst, mem, cpc, cn, wc, up, restarts>>

\* The claim's watch says interrupt or lost: stop main (WithdrawOrStop).
WStop(p) ==
    /\ up[p] /\ wpc[p] = "wait"
    /\ LET n == wc[p].n IN
       /\ \/ res[n].uid # wc[p].uid
          \/ res[n].interrupted
       /\ main[p].st \in {"offered", "running"}
       /\ main' = [main EXCEPT ![p].st = "done"]
    /\ UNCHANGED <<ts, res, nextUID, pst, mem, cpc, cn, wpc, wc, up, restarts>>

\* main is done: complete the claim, fenced by its UID and pod (Complete),
\* or report nothing if it was lost.
WComplete(p) ==
    /\ up[p] /\ wpc[p] = "wait" /\ main[p].st = "done"
    /\ LET n == wc[p].n IN
       res' = IF res[n].uid = wc[p].uid THEN [res EXCEPT ![n].completed = TRUE] ELSE res
    /\ main' = [main EXCEPT ![p] = MainIdle]
    /\ wpc' = [wpc EXCEPT ![p] = "idle"]
    /\ wc' = [wc EXCEPT ![p] = NoClaim]
    /\ UNCHANGED <<ts, nextUID, pst, mem, cpc, cn, up, restarts>>

\* The worker container dies (OOM, a panic, a failed API call at start-up).
\* main is another container and runs on.
WCrash(p) ==
    /\ WorkerCrash /\ up[p] /\ restarts[p] < 1
    /\ up' = [up EXCEPT ![p] = FALSE]
    /\ restarts' = [restarts EXCEPT ![p] = @ + 1]
    /\ wpc' = [wpc EXCEPT ![p] = "down"]
    /\ wc' = [wc EXCEPT ![p] = NoClaim]
    /\ UNCHANGED <<ts, res, nextUID, pst, mem, cpc, cn, main>>

\* The kubelet starts it again (after CrashLoopBackOff).
WStart(p) ==
    /\ ~up[p] /\ wpc[p] = "down"
    /\ up' = [up EXCEPT ![p] = TRUE]
    /\ wpc' = [wpc EXCEPT ![p] = "settle"]
    /\ UNCHANGED <<ts, res, nextUID, pst, mem, cpc, cn, wc, restarts, main>>

\* RecoverPool -> settleCurrent (pool.go:478): withdraw or stop main's task,
\* wait for main to be done with it.
WSettle(p) ==
    /\ up[p] /\ wpc[p] = "settle"
    /\ IF main[p].st = "idle"
       THEN /\ wpc' = [wpc EXCEPT ![p] = "failown"]
            /\ UNCHANGED main
       ELSE IF main[p].st = "done"
            THEN /\ main' = [main EXCEPT ![p] = MainIdle]
                 /\ wpc' = [wpc EXCEPT ![p] = "failown"]
            ELSE /\ main' = [main EXCEPT ![p].st = "done"]
                 /\ UNCHANGED wpc
    /\ UNCHANGED <<ts, res, nextUID, pst, mem, cpc, cn, wc, up, restarts>>

\* RecoverPool -> FailOwn (protocol.go:438): complete as Error every
\* incomplete result this pod holds.
WFailOwn(p) ==
    /\ up[p] /\ wpc[p] = "failown"
    /\ res' = [n \in Nodes |-> IF res[n].uid # NoUID /\ res[n].pod = p /\ ~res[n].completed
                                THEN [res[n] EXCEPT !.completed = TRUE] ELSE res[n]]
    /\ wpc' = [wpc EXCEPT ![p] = "idle"]
    /\ UNCHANGED <<ts, nextUID, pst, mem, cpc, cn, wc, up, restarts, main>>

-----------------------------------------------------------------------------
(* main container (emissary --loop)                                         *)

MTake(p) ==
    /\ main[p].st = "offered"
    /\ main' = [main EXCEPT ![p].st = "running"]
    /\ UNCHANGED <<ts, res, nextUID, pst, mem, cpc, cn, wpc, wc, up, restarts>>

MFinish(p) ==
    /\ main[p].st = "running"
    /\ main' = [main EXCEPT ![p].st = "done"]
    /\ UNCHANGED <<ts, res, nextUID, pst, mem, cpc, cn, wpc, wc, up, restarts>>

-----------------------------------------------------------------------------
Controller ==
    \/ CBegin \/ CPersist \/ CReplaceGet \/ CReplaceCreate \/ CRetry
    \/ \E n \in Nodes :
        \/ CDispatch(n) \/ CReplaceDrop(n) \/ CDiscard(n) \/ CApply(n)
        \/ CRelease(n) \/ CDeadClaim(n) \/ CTaskSetLost(n)

Worker(p) ==
    \/ WCandidate(p) \/ WCreate(p) \/ WGetTask(p) \/ WOffer(p) \/ WStop(p)
    \/ WComplete(p) \/ WCrash(p) \/ WStart(p) \/ WSettle(p) \/ WFailOwn(p)
    \/ MTake(p) \/ MFinish(p)

Next == Controller \/ \E p \in Pods : Worker(p)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Properties                                                               *)

TypeOK ==
    /\ cpc \in {"idle", "busy", "replace_get", "replace_create"}
    /\ \A n \in Nodes : pst[n].phase \in Phases /\ mem[n].phase \in Phases
    /\ \A p \in Pods : main[p].st \in {"idle", "offered", "running", "done"}

\* A node the persisted status has finished (ended, task result synced) has
\* no task still running: its dependants, its retry and its exit handler go
\* on only once its task has stopped, as for a pod's node.
FinishedNodeNotRunning ==
    \A p \in Pods :
        main[p].st = "running" => ~Finished(pst[main[p].n])

\* No two attempts of the step run at once.
AtMostOneRunning ==
    Cardinality({p \in Pods : main[p].st = "running"}) <= 1

\* The controller never deletes a claim whose task main is running for a
\* TaskSet that exists: such a claim is the workflow's only claim on it.
\* (Checked as: a running task's claim exists.)
RunningClaimHeld ==
    \A p \in Pods :
        (main[p].st = "running" /\ up[p] /\ wpc[p] = "wait")
            => res[main[p].n].uid = wc[p].uid \/ res[main[p].n].interrupted

\* A claim's outputs are applied only to the node whose TaskSet it claimed.
OutputsToRightTask ==
    \A n \in Nodes :
        (pst[n].phase = "ok" /\ pst[n].tsuid # NoUID) =>
            (res[n].uid = NoUID \/ res[n].tsuid = pst[n].tsuid \/ ~res[n].completed)

=============================================================================
