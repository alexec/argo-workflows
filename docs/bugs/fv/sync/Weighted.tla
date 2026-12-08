----------------------------- MODULE Weighted -----------------------------
(***************************************************************************)
(* prioritySemaphore (semaphore.go) bookkeeping: lockHolder (H), the       *)
(* golang.org/x/sync Weighted semaphore (size, taken), and the cached      *)
(* limit (cached_limit.go) with resize on change (semaphore.go:95).        *)
(* Each Go method is one step (all run under sm.lock).                     *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS Keys, MaxLimit

VARIABLES
    H,        \* lockHolder
    size,     \* Weighted size
    taken,    \* Weighted cur
    src,      \* limit in the ConfigMap
    cached,   \* cachedLimit.limit
    over      \* history: an acquire happened when |H| >= limit

vars == <<H, size, taken, src, cached, over>>
Min(a, b) == IF a < b THEN a ELSE b

Init == /\ H = {} /\ size = 0 /\ taken = 0 /\ src \in 0..MaxLimit /\ cached = 0 /\ over = FALSE

\* getLimit (semaphore.go:55): refresh; on change, resize (:95)
Refresh == /\ cached # src
           /\ cached' = src
           /\ size' = src
           /\ taken' = Min(Cardinality(H), src)
           /\ UNCHANGED <<H, src, over>>

SetLimit == /\ \E n \in 0..MaxLimit : src' = n
            /\ UNCHANGED <<H, size, taken, cached, over>>

\* tryAcquire: checkAcquire (getLimit, TryAcquire+Release) then acquire (:179)
Acquire(k) == /\ k \notin H
              /\ cached = src           \* getLimit refreshed first (or TTL not expired: see AcquireStale)
              /\ cached > 0
              /\ taken < size
              /\ H' = H \cup {k}
              /\ taken' = taken + 1
              /\ over' = (over \/ Cardinality(H) >= cached)
              /\ UNCHANGED <<size, src, cached>>

\* reacquire at startup (:196): register; take a slot if one is free
Reacquire(k) == /\ k \notin H
                /\ H' = H \cup {k}
                /\ taken' = IF taken < size THEN taken + 1 ELSE taken
                /\ UNCHANGED <<size, src, cached, over>>

\* release (:112): getLimit; delete; Release(1) only when |H| < limit
Release(k) == /\ k \in H
              /\ LET H1 == H \ {k} IN
                 /\ H' = H1
                 /\ taken' = IF Cardinality(H1) >= cached THEN taken ELSE taken - 1
              /\ UNCHANGED <<size, src, cached, over>>

Next == Refresh \/ SetLimit \/ \E k \in Keys : Acquire(k) \/ Reacquire(k) \/ Release(k)
Spec == Init /\ [][Next]_vars

\* Weighted never panics (Release more than held) and tracks the holders
WeightedConsistent == taken = Min(Cardinality(H), size) /\ taken >= 0
SizeIsLimit == size = cached
NoAcquireOverLimit == ~over
=============================================================================
