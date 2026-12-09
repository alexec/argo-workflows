---------------------------- MODULE NestedHooks ----------------------------
(***************************************************************************)
(* Exit hooks of nested DAG tasks under `argo stop` (#15088).              *)
(*                                                                         *)
(* The workflow is a chain: the root DAG runs task 1 (a DAG, "level1"),    *)
(* task 1 runs task 2 (a DAG, "level2"), task 2 runs task 3 (a pod, the    *)
(* "stopped-job"). Each task has an exit hook (one pod). Line references   *)
(* are to argo-workflows at f75d4576c.                                     *)
(*                                                                         *)
(* One reconcile is one step. It is one walk, top-down in the calls and    *)
(* bottom-up in the effects: Engine.Execute of boundary b (engine.go:76)   *)
(* visits task b+1, which calls Execute of boundary b+1 first when the     *)
(* task node is not fulfilled (engine.go:107, executeTemplate), then       *)
(* drives the exit hook of task b+1 (processHooks, hook_handler.go:52),    *)
(* then finalizes boundary b (engine.go:688).                              *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    WAIT_FOR_NESTED_BOUNDARY \* TRUE: the fix. finalize does not end the boundary while a nested DAG or Steps task has not finished (a pod task does not hold it).

Tasks == 1..3
\* st[i]: the node of task i. "none" (not created), "Running", "Failed" (fulfilled).
\* hk[i]: the exit hook node of task i. "none", "Running", "Done".
VARIABLES st, hk, stop

vars == <<st, hk, stop>>

Init == st = [i \in Tasks |-> "Running"]
        /\ hk = [i \in Tasks |-> "none"]
        /\ stop = FALSE

\* argo stop: spec.shutdown = Stop (operator.go GetShutdownStrategy).
Stop == /\ ~stop /\ stop' = TRUE /\ UNCHANGED <<st, hk>>

\* The running pod of task 3 is killed by execution control under Stop
\* (exec_control.go:49-58), and pod reconciliation records it Failed (operator.go:1635).
PodKilled == /\ stop /\ st[3] = "Running"
             /\ st' = [st EXCEPT ![3] = "Failed"]
             /\ UNCHANGED <<hk, stop>>

\* The exit hook pod finishes (pod reconciliation).
HookDone(i) == /\ hk[i] = "Running"
               /\ hk' = [hk EXCEPT ![i] = "Done"]
               /\ UNCHANGED <<st, stop>>

\* The effect of one reconcile, as a function of the state.
\* Execute(b) is called for boundary b only when its node is not fulfilled (b = 0 is the workflow).
\* hooksDone(i): driveExitHook returns true when the task node is not fulfilled
\* (hook_handler.go:67 `!node.Fulfilled()`), and the hook's state when it is.
\* Hook creation under Stop is allowed (ShouldExecute(true), hook_handler.go:74).
Fulfilled(s, i) == s[i] = "Failed"

\* The workflow ends (operator.go markWorkflowPhase) when the root boundary has ended.
\* Model it as: task 1 fulfilled and its hook done and stop.
WorkflowDone == Fulfilled(st, 1) /\ hk[1] = "Done"


\* One boundary b (0, 1, 2) after its task t = b+1 was visited. Returns <<st, hk>>.
Boundary(b, s, h) ==
    LET t == b + 1
        \* processHooks: create the exit hook once the task is fulfilled (hook_handler.go:73-92)
        h1 == IF Fulfilled(s, t) /\ h[t] = "none" THEN [h EXCEPT ![t] = "Running"] ELSE h
        hooksDone == IF Fulfilled(s, t) THEN h1[t] = "Done" ELSE TRUE
        \* a nested DAG task (tasks 1 and 2) holds the boundary with the fix; a pod task (3) does not
        running == t < 3 /\ s[t] = "Running"
        \* finalize (engine.go:692): under Stop the boundary fails when all hooks are done
        ends == stop /\ hooksDone /\ (WAIT_FOR_NESTED_BOUNDARY => ~running)
        s1 == IF b >= 1 /\ ends THEN [s EXCEPT ![b] = "Failed"] ELSE s
    IN <<s1, h1>>

\* operate: Execute(2), then Execute(1), then Execute(0) in the order of the nested calls.
\* Execute(b) runs only if the node of boundary b is not fulfilled (it is a task of Execute(b-1),
\* and a fulfilled node is not entered again, operator.go executeTemplate). The root is
\* not fulfilled while the workflow runs.
Reconcile ==
    /\ stop
    \* pod reconciliation runs first and execution control has failed the running pod of task 3
    \* (exec_control.go:49-58, operator.go:1526), so task 3 is not Running here.
    /\ st[3] # "Running"
    /\ LET r2 == IF ~Fulfilled(st, 2) THEN Boundary(2, st, hk) ELSE <<st, hk>>
           r1 == IF ~Fulfilled(st, 1) THEN Boundary(1, r2[1], r2[2]) ELSE r2
           r0 == IF ~(WorkflowDone) THEN Boundary(0, r1[1], r1[2]) ELSE r1
       IN /\ st' = r0[1] /\ hk' = r0[2]
    /\ UNCHANGED stop
    /\ (st' # st \/ hk' # hk)

Next == Stop \/ PodKilled \/ Reconcile \/ \E i \in Tasks: HookDone(i)

Spec == Init /\ [][Next]_vars

TypeOK == /\ st \in [Tasks -> {"none", "Running", "Failed"}]
          /\ hk \in [Tasks -> {"none", "Running", "Done"}]

\* A node that ended is never left with a child that still runs: nothing enters the child again.
NoOrphanedRunningNode ==
    \A i \in 1..2: Fulfilled(st, i) => st[i+1] # "Running"

\* When the workflow is done, every task ended and every exit hook ran to the end.
CleanCompletion ==
    WorkflowDone => \A i \in Tasks: Fulfilled(st, i) /\ hk[i] = "Done"

\* Used with the fix, to show that the workflow can finish.
NeverCompletes == ~(WorkflowDone /\ \A i \in Tasks: Fulfilled(st, i) /\ hk[i] = "Done")
=============================================================================
