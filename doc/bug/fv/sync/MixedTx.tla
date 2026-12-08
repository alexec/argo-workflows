----------------------------- MODULE MixedTx -----------------------------
(***************************************************************************)
(* One workflow-level synchronization with an in-memory mutex M and a      *)
(* database mutex D (the documented way to migrate between them).          *)
(* TryAcquire (sync_manager.go:477) runs tryAcquireImpl inside a database  *)
(* transaction (:533). tryAcquireImpl calls tryAcquire on every lock (:671)*)
(* - the in-memory one changes lockHolder at once (semaphore.go:181);      *)
(* - the database one writes in the transaction.                           *)
(* When the transaction fails, the workflow status is rolled back (:539)   *)
(* and the database is rolled back. Is the in-memory lock rolled back?     *)
(*                                                                         *)
(* Workflows: a needs {M, D}; b needs {M}; c needs {D}.                    *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    ROLLBACK_MEMORY,  \* FALSE = Go: in-memory acquisition survives an aborted transaction
    ALLOW_ABORT       \* the transaction can fail (serialization conflict, error)

WF == {"a", "b", "c"}
Needs == [w \in WF |-> CASE w = "a" -> {"M", "D"} [] w = "b" -> {"M"} [] w = "c" -> {"D"}]

VARIABLES
    phase,     \* WF -> "pending" | "running" | "done"
    mem,       \* holder of in-memory M ("" = none)
    db,        \* holder of database D ("" = none)
    stHold     \* WF -> SUBSET {"M","D"} : status.synchronization.mutex.holding

vars == <<phase, mem, db, stHold>>

Init ==
    /\ phase = [w \in WF |-> "pending"]
    /\ mem = ""
    /\ db = ""
    /\ stHold = [w \in WF |-> {}]

Free(l, w) == IF l = "M" THEN mem \in {"", w} ELSE db \in {"", w}

\* One attempt of the retry loop: all checkAcquire calls pass (:643-661), then
\* tryAcquire on each lock; the transaction commits or aborts.
AttemptCommit(w) ==
    /\ phase[w] = "pending"
    /\ \A l \in Needs[w] : Free(l, w)
    /\ mem' = IF "M" \in Needs[w] THEN w ELSE mem
    /\ db' = IF "D" \in Needs[w] THEN w ELSE db
    /\ stHold' = [stHold EXCEPT ![w] = Needs[w]]
    /\ phase' = [phase EXCEPT ![w] = "running"]

AttemptAbort(w) ==
    /\ ALLOW_ABORT
    /\ phase[w] = "pending"
    /\ \A l \in Needs[w] : Free(l, w)
    /\ mem' = IF "M" \in Needs[w] /\ ~ROLLBACK_MEMORY THEN w ELSE mem   \* semaphore.go:181, never undone
    /\ UNCHANGED <<db, stHold, phase>>                                 \* tx rolled back; status restored :539

\* A workflow ends, or a Pending one is terminated after a TryAcquire that
\* returned "not acquired" (operator.go:627) or an error that is not
\* retryable (operator.go:336). All call ReleaseAll, which reads the status
\* (sync_manager.go:765).
End(w) ==
    /\ phase[w] # "done"
    /\ phase[w] = "pending" => ~(\A l \in Needs[w] : Free(l, w)) \/ ALLOW_ABORT
    /\ mem' = IF "M" \in stHold[w] /\ mem = w THEN "" ELSE mem
    /\ db' = IF "D" \in stHold[w] /\ db = w THEN "" ELSE db
    /\ stHold' = [stHold EXCEPT ![w] = {}]
    /\ phase' = [phase EXCEPT ![w] = "done"]

Next == \E w \in WF : AttemptCommit(w) \/ AttemptAbort(w) \/ End(w)

Spec == Init /\ [][Next]_vars

\* a lock is held only by a workflow that is running (or about to, in the same reconcile)
NoStaleHolder ==
    /\ mem # "" => phase[mem] # "done"
    /\ db # "" => phase[db] # "done"

\* the in-memory lock agrees with the workflow status that ReleaseAll reads
MemMatchesStatus == mem # "" => "M" \in stHold[mem]
=============================================================================
