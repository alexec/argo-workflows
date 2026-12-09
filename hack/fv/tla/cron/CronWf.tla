---------------------------- MODULE CronWf ----------------------------
\* Model of workflow/cron (argo-workflows main, f75d4576c): one CronWorkflow,
\* its Workflows, the cron trigger (Run), the controller work queue
\* (processNextCronItem), syncAll, informer caches, and controller restart.
\* Time is a count of schedule slots. Slot t fires at clock value t.
\* The clock moves on only when the system is quiet (a slot is much longer than
\* one reconcile), except that an unsynced workflow informer can last across slots.
EXTENDS Naturals, FiniteSets

CONSTANTS
    MAX_T,            \* last schedule slot
    POLICY,           \* "Allow" | "Forbid" | "Replace"
    DEADLINE,         \* startingDeadlineSeconds in slots (0 = unset: no missed run is started)
    GC,               \* TRUE: a finished workflow is deleted (ttlStrategy, history limit, archive)
    MAX_RESTARTS,     \* controller restarts (a restart or a leader change)
    RESTART_MID_OP,   \* TRUE: a restart can come between the Create and the status patch
    FIX_LST,          \* TRUE: persistUpdate sends lastScheduledTime only if this run changed it
    FIX_OWN,          \* TRUE: run() stops at once when its own workflow is already in the active list
    FIX_WAIT_SYNC     \* TRUE: syncAll waits until the workflow informer has synced

Slots == 1..MAX_T
Max(a, b) == IF a > b THEN a ELSE b

VARIABLES
    now, ticked,                \* clock; the cron trigger of this slot has started
    wf, cnt,                    \* server: state of the workflow of each slot; create count
    srvLst, srvAct,             \* server: status.lastScheduledTime (0 = nil), status.active
    cache, wfCache, wfSynced,   \* informers
    queued, job, ops,           \* work queue; the cron job's operation context; running operations
    restarts, reconciled,       \* reconciled: syncAll ran since the last restart
    maxLst, selfKilled          \* history variables for the properties

vars == <<now, ticked, wf, cnt, srvLst, srvAct, cache, wfCache, wfSynced,
          queued, job, ops, restarts, reconciled, maxLst, selfKilled>>

Idle == [pc |-> "idle"]
Snap(l, a) == [valid |-> TRUE, lst |-> l, act |-> a]
NoSnap == [valid |-> FALSE, lst |-> 0, act |-> {}]
Found(s) == s \in {"run", "done"}

TypeOK ==
    /\ now \in 0..MAX_T /\ ticked \in BOOLEAN
    /\ wf \in [Slots -> {"none", "run", "done", "gone"}]
    /\ cnt \in [Slots -> 0..3]
    /\ srvLst \in 0..MAX_T /\ srvAct \subseteq Slots
    /\ wfSynced \in BOOLEAN /\ queued \in BOOLEAN

Init ==
    /\ now = 0 /\ ticked = TRUE
    /\ wf = [t \in Slots |-> "none"] /\ cnt = [t \in Slots |-> 0]
    /\ srvLst = 0 /\ srvAct = {}
    /\ cache = Snap(0, {}) /\ wfCache = wf /\ wfSynced = TRUE
    /\ queued = TRUE /\ job = NoSnap
    /\ ops = [i \in 1..2 |-> Idle]
    /\ restarts = 0 /\ reconciled = TRUE /\ maxLst = 0 /\ selfKilled = FALSE

\* ---- helpers ----

\* shouldOutstandingWorkflowsBeRun (operator.go:348): the latest missed slot, if inside the deadline.
Missed(c) ==
    LET cands == {t \in Slots : t > c.lst /\ t <= now}
        latest == CHOOSE t \in cands : \A u \in cands : u <= t
    IN IF c.lst = 0 \/ cands = {} \/ DEADLINE = 0 THEN 0
       ELSE IF now - latest < DEADLINE THEN latest ELSE 0

\* reconcileActiveWfs (operator.go:390): the active list is the workflows that exist and are not finished.
RunningIn(w) == {t \in Slots : w[t] = "run"}

\* A patch is one API call: it ends long before the workflow it records can finish.
Pending(t) == \E i \in 1..2 : ops[i].pc = "patch" /\ ops[i].t = t

CtrlBusy == \E i \in 1..2 : ops[i].pc # "idle" /\ ops[i].src = "ctrl"

\* ---- actions ----

\* run() up to the API call: enforceRuntimePolicy (operator.go:275), terminateOutstandingWorkflows
\* (operator.go:317), then SubmitWorkflow Create (operator.go:138). It reads only the snapshot o,
\* so the policy check and the Create are one step. The patch is a later step.
RunStep(i, o) ==
    LET own == FIX_OWN /\ o.t \in o.act
        forbidSkip == POLICY = "Forbid" /\ o.act # {}
        replace == POLICY = "Replace" /\ o.act # {} /\ ~own
        w2 == IF replace
              THEN [t \in Slots |-> IF t \in o.act /\ wf[t] = "run" THEN "done" ELSE wf[t]]
              ELSE wf
        create == ~own /\ ~forbidSkip /\ w2[o.t] \in {"none", "gone"}
        exists == ~own /\ ~forbidSkip /\ w2[o.t] \in {"run", "done"}
    IN /\ wf' = IF create THEN [w2 EXCEPT ![o.t] = "run"] ELSE w2
       /\ cnt' = IF create THEN [cnt EXCEPT ![o.t] = @ + 1] ELSE cnt
       /\ selfKilled' = (selfKilled \/ (replace /\ o.t \in o.act /\ wf[o.t] = "run"))
       /\ ops' = [ops EXCEPT ![i] = [o EXCEPT !.pc = "patch",
              !.nl = IF create THEN o.t
                     ELSE IF own \/ exists THEN Max(o.lst, o.t)   \* operator.go:143-148 (#17717)
                     ELSE o.lst,
              !.na = IF create THEN o.act \cup {o.t} ELSE o.act]]

\* robfig/cron fires the job: Run() (operator.go:93). It takes no lock (controller.go: keyLock is
\* held by processNextCronItem and syncCronWorkflow only).
Fire(i) ==
    /\ ~ticked /\ now >= 1 /\ job.valid /\ ops[i] = Idle
    /\ ~FIX_WAIT_SYNC \/ reconciled
    /\ RunStep(i, [pc |-> "exec", src |-> "fire", t |-> now, lst |-> job.lst, act |-> job.act,
                    nl |-> 0, na |-> {}])
    /\ ticked' = TRUE
    /\ UNCHANGED <<now, srvLst, srvAct, cache, wfCache, wfSynced, queued, job, restarts, reconciled, maxLst>>

\* No cron job exists (after a restart): the slot fires nothing.
SkipFire ==
    /\ ~ticked /\ now >= 1 /\ ~job.valid /\ ticked' = TRUE
    /\ UNCHANGED <<now, wf, cnt, srvLst, srvAct, cache, wfCache, wfSynced, queued, job, ops,
                   restarts, reconciled, maxLst, selfKilled>>

\* processNextCronItem (controller.go:148): reads the cached CronWorkflow, runs a missed slot
\* (runOutstandingWorkflows) or else replaces the cron job with one that holds the cached copy.
Process(i) ==
    /\ queued /\ cache.valid /\ ~CtrlBusy /\ ops[i] = Idle
    /\ ~FIX_WAIT_SYNC \/ reconciled
    /\ queued' = FALSE
    /\ LET m == Missed(cache) IN
       IF m # 0
       THEN /\ RunStep(i, [pc |-> "exec", src |-> "ctrl", t |-> m, lst |-> cache.lst,
                           act |-> cache.act, nl |-> 0, na |-> {}])
            /\ UNCHANGED job
       ELSE /\ job' = cache
            /\ UNCHANGED <<ops, wf, cnt, selfKilled>>
    /\ UNCHANGED <<now, ticked, srvLst, srvAct, cache, wfCache, wfSynced, restarts, reconciled, maxLst>>

\* persistUpdate (operator.go:196): a merge patch of the whole status. An empty list is omitted.
Patch(i) ==
    /\ ops[i].pc = "patch"
    /\ LET o == ops[i]
           l == IF FIX_LST /\ o.nl = o.lst THEN srvLst ELSE o.nl
           a == IF o.na = {} THEN srvAct ELSE o.na
       IN /\ srvLst' = l /\ srvAct' = a
          /\ maxLst' = Max(maxLst, l)
          /\ job' = IF o.src = "fire" THEN Snap(l, a) ELSE job   \* woc.cronWf = patch response
    /\ ops' = [ops EXCEPT ![i] = Idle]
    /\ UNCHANGED <<now, ticked, wf, cnt, cache, wfCache, wfSynced, queued, restarts, reconciled, selfKilled>>

\* syncAll -> syncCronWorkflow -> reconcileActiveWfs (controller.go:268, 301, operator.go:390)
\* persistCurrentWorkflowStatus (operator.go:200): replaces status.active.
SyncAll ==
    /\ cache.valid /\ ~CtrlBusy
    /\ (~FIX_WAIT_SYNC \/ wfSynced)
    /\ srvAct' = RunningIn(wfCache)
    /\ reconciled' = TRUE
    /\ UNCHANGED <<now, ticked, wf, cnt, srvLst, cache, wfCache, wfSynced, queued, job, ops,
                   restarts, maxLst, selfKilled>>

\* The CronWorkflow informer delivers the server state and queues the key (controller.go:240).
DeliverCron ==
    /\ \/ ~cache.valid \/ cache.lst # srvLst \/ cache.act # srvAct
    /\ cache' = Snap(srvLst, srvAct) /\ queued' = TRUE
    /\ UNCHANGED <<now, ticked, wf, cnt, srvLst, srvAct, wfCache, wfSynced, job, ops,
                   restarts, reconciled, maxLst, selfKilled>>

\* The Workflow informer syncs or catches up (controller.go:125: no WaitForCacheSync).
DeliverWf ==
    /\ wfCache # wf \/ ~wfSynced
    /\ wfCache' = wf /\ wfSynced' = TRUE
    /\ UNCHANGED <<now, ticked, wf, cnt, srvLst, srvAct, cache, queued, job, ops,
                   restarts, reconciled, maxLst, selfKilled>>

\* The workflow controller finishes a workflow (success, failure, or activeDeadlineSeconds).
WfDone(t) ==
    /\ ticked /\ ~Pending(t) /\ wf[t] = "run" /\ wf' = [wf EXCEPT ![t] = "done"]
    /\ UNCHANGED <<now, ticked, cnt, srvLst, srvAct, cache, wfCache, wfSynced, queued, job, ops,
                   restarts, reconciled, maxLst, selfKilled>>

WfGC(t) ==
    /\ ticked /\ ~Pending(t) /\ GC /\ wf[t] = "done" /\ wf' = [wf EXCEPT ![t] = "gone"]
    /\ UNCHANGED <<now, ticked, cnt, srvLst, srvAct, cache, wfCache, wfSynced, queued, job, ops,
                   restarts, reconciled, maxLst, selfKilled>>

\* The controller restarts or loses the lease (main.go:185): all in-memory state is lost.
Restart ==
    /\ restarts < MAX_RESTARTS /\ (RESTART_MID_OP \/ \A i \in 1..2 : ops[i] = Idle)
    /\ restarts' = restarts + 1 /\ reconciled' = FALSE
    /\ ops' = [i \in 1..2 |-> Idle] /\ job' = NoSnap /\ cache' = NoSnap
    /\ wfCache' = [t \in Slots |-> "none"] /\ wfSynced' = FALSE /\ queued' = FALSE
    /\ UNCHANGED <<now, ticked, wf, cnt, srvLst, srvAct, maxLst, selfKilled>>

\* The clock moves on when the system is quiet.
Quiet ==
    /\ ticked /\ ~queued /\ \A i \in 1..2 : ops[i] = Idle
    /\ cache = Snap(srvLst, srvAct)
    /\ wfSynced => wfCache = wf
    /\ wfSynced => RunningIn(wfCache) = cache.act   \* syncAll has caught up (it runs every 10 s)

Tick ==
    /\ now < MAX_T /\ Quiet
    /\ now' = now + 1 /\ ticked' = FALSE
    /\ UNCHANGED <<wf, cnt, srvLst, srvAct, cache, wfCache, wfSynced, queued, job, ops,
                   restarts, reconciled, maxLst, selfKilled>>

Next ==
    \/ \E i \in 1..2 : Fire(i) \/ Process(i) \/ Patch(i)
    \/ SkipFire \/ SyncAll \/ DeliverCron \/ DeliverWf \/ Restart \/ Tick
    \/ \E t \in Slots : WfDone(t) \/ WfGC(t)

Spec == Init /\ [][Next]_vars

\* ---- properties ----

\* Forbid: never two workflows of one CronWorkflow run at the same time.
ForbidAtMostOneActive ==
    POLICY = "Forbid" => Cardinality({t \in Slots : wf[t] = "run"}) <= 1

\* No schedule time makes two workflows.
OnePerSchedule == \A t \in Slots : cnt[t] <= 1

\* status.lastScheduledTime never moves back.
LSTNeverReverts == srvLst >= maxLst

\* Replace never stops the workflow of the run that does the replacing.
NoSelfTerminate == ~selfKilled
=======================================================================
