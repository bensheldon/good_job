-------------------------------- MODULE Order --------------------------------
(* A design: workers dequeue jobs in the order of the dequeue query, while
   time passes, jobs retry, and a queue is paused. README.md maps each
   action to its Ruby method. The promises are in OrderIdeal.tla. *)
EXTENDS Naturals, FiniteSets

CONSTANTS
  Jobs, None,
  MaxNow,      \* how far the clock runs
  MaxRetries,
  Sort,        \* config.dequeue_query_sort: "created_at" (today's default) or "scheduled_at"
  Mutant

Workers == {"w_all", "w_a"}
Queues  == {"a", "b"}
Works(w, q) == w = "w_all" \/ q = "a"

VARIABLES now, priority, created, schedule, queue, paused, owner, finished, retries, pauses

vars == <<now, priority, created, schedule, queue, paused, owner, finished, retries, pauses>>
fixed == <<priority, created, queue>>

Init ==
  /\ now = 0
  /\ priority \in [Jobs -> 0..1]
  /\ created = [j \in Jobs |-> 0]
  /\ schedule \in [Jobs -> 0..1]
  /\ queue \in [Jobs -> Queues]
  /\ paused = {} /\ pauses = 0
  /\ owner = [j \in Jobs |-> None]
  /\ finished = [j \in Jobs |-> FALSE]
  /\ retries = 0

Tick ==
  /\ now < MaxNow /\ now' = now + 1
  /\ UNCHANGED <<fixed, schedule, paused, owner, finished, retries, pauses>>

\* GoodJob.pause(queue:) and GoodJob.unpause
Pause(q) ==
  /\ pauses < 1 /\ q \notin paused
  /\ paused' = paused \cup {q} /\ pauses' = pauses + 1
  /\ UNCHANGED <<now, fixed, schedule, owner, finished, retries>>

Unpause(q) ==
  /\ q \in paused /\ paused' = paused \ {q}
  /\ UNCHANGED <<now, fixed, schedule, owner, finished, retries, pauses>>

\* The WHERE of the dequeue query: unfinished, not claimed, only_scheduled,
\* the worker's queues, exclude_paused.
Candidate(w, j) ==
  /\ ~finished[j] /\ owner[j] = None
  /\ schedule[j] <= now \/ Mutant = "ignore_schedule"
  /\ Works(w, queue[j]) \/ Mutant = "ignore_queue"
  /\ queue[j] \notin paused \/ Mutant = "ignore_pause"

\* The ORDER BY of the dequeue query (dequeueing_ordered).
SortKey(j) == IF Sort = "created_at" THEN created[j] ELSE schedule[j]
Ahead(j, k) ==
  IF Mutant = "ignore_priority" THEN SortKey(j) < SortKey(k)
  ELSE IF Mutant = "newest_first" THEN \/ priority[j] < priority[k]
                                       \/ priority[j] = priority[k] /\ SortKey(j) > SortKey(k)
  ELSE \/ priority[j] < priority[k]
       \/ priority[j] = priority[k] /\ SortKey(j) < SortKey(k)

\* Job.perform_with_lock: the first row of the query.
Take(w, j) ==
  /\ Candidate(w, j)
  /\ ~\E k \in Jobs : Candidate(w, k) /\ Ahead(k, j)
  /\ owner' = [owner EXCEPT ![j] = w]
  /\ UNCHANGED <<now, fixed, schedule, paused, finished, retries, pauses>>

\* The end of Job#perform: finished, or put back to retry at a later time.
\* A job that is put back keeps its row, and so its created_at.
Finish(j) ==
  /\ owner[j] # None
  /\ owner' = [owner EXCEPT ![j] = None]
  /\ \/ finished' = [finished EXCEPT ![j] = TRUE] /\ UNCHANGED <<schedule, retries>>
     \/ /\ retries < MaxRetries /\ now < MaxNow
        /\ schedule' = [schedule EXCEPT ![j] = now + 1]
        /\ retries' = retries + 1
        /\ UNCHANGED finished
  /\ UNCHANGED <<now, fixed, paused, pauses>>

Work == \/ \E w \in Workers, j \in Jobs : Take(w, j)
        \/ \E j \in Jobs : Finish(j)
Next == Work \/ Tick \/ \E q \in Queues : Pause(q) \/ Unpause(q)
Spec == Init /\ [][Next]_vars
FairSpec == Spec /\ WF_vars(Work) /\ WF_vars(Tick) /\ WF_vars(\E q \in Queues : Unpause(q))

Ideal == INSTANCE OrderIdeal WITH Workers <- Workers, Works <- Works

NotBeforeScheduled    == Ideal!NotBeforeScheduled
RightQueue            == Ideal!RightQueue
TakesFirst            == Ideal!TakesFirst
EventuallyAllFinished == Ideal!EventuallyAllFinished

\* --- states that must be reachable, each stated as its denial ---

NeverRetried   == retries = 0
NeverAllDone   == \E j \in Jobs : ~finished[j]
NeverTwoOwned  == Cardinality({j \in Jobs : owner[j] # None}) <= 1
=============================================================================
