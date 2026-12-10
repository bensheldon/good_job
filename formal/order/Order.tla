-------------------------------- MODULE Order --------------------------------
(* A design: workers dequeue jobs in the order of the dequeue query, while
   time passes, jobs retry, and a queue is paused. Written in PlusCal.
   README.md maps each step to its Ruby method. The promises are in
   OrderIdeal.tla. *)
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

(* --algorithm Order

variables
  now = 0,
  priority \in [Jobs -> 0..1],
  created = [j \in Jobs |-> 0],
  schedule \in [Jobs -> 0..1],
  queue \in [Jobs -> Queues],
  paused = {}, pauses = 0,
  owner = [j \in Jobs |-> None],
  finished = [j \in Jobs |-> FALSE],
  retries = 0;

define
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
end define;

\* A worker thread.
fair process worker \in Workers
variable mine = None;
begin
Take:
  while TRUE do
    \* Job.perform_with_lock: the first row of the dequeue query.
    with j \in Jobs do
      await Candidate(self, j);
      await ~\E k \in Jobs : Candidate(self, k) /\ Ahead(k, j);
      owner[j] := self;
      mine := j;
    end with;
Finish:
    \* The end of Job#perform: finished, or put back to retry at a later time.
    \* A job that is put back keeps its row, and so its created_at.
    either
      finished[mine] := TRUE;
    or
      await retries < MaxRetries /\ now < MaxNow;
      schedule[mine] := now + 1;
      retries := retries + 1;
    end either;
    owner[mine] := None;
  end while;
end process;

\* Time passes.
fair process clock = "clock"
begin
Tick:
  while now < MaxNow do
    now := now + 1;
  end while;
end process;

\* GoodJob.pause(queue:), from the dashboard. Not fair: nobody has to pause.
process pauser = "pauser"
begin
Pause:
  with q \in Queues do
    await pauses < 1 /\ q \notin paused;
    paused := paused \cup {q};
    pauses := pauses + 1;
  end with;
end process;

\* GoodJob.unpause. Fair: a queue does not stay paused for ever.
fair process unpauser = "unpauser"
begin
Unpause:
  while TRUE do
    with q \in paused do
      paused := paused \ {q};
    end with;
  end while;
end process;

end algorithm; *)
\* BEGIN TRANSLATION (chksum(pcal) = "2e6d2d22" /\ chksum(tla) = "26016328")
VARIABLES now, priority, created, schedule, queue, paused, pauses, owner, 
          finished, retries, pc

(* define statement *)
Candidate(w, j) ==
  /\ ~finished[j] /\ owner[j] = None
  /\ schedule[j] <= now \/ Mutant = "ignore_schedule"
  /\ Works(w, queue[j]) \/ Mutant = "ignore_queue"
  /\ queue[j] \notin paused \/ Mutant = "ignore_pause"


SortKey(j) == IF Sort = "created_at" THEN created[j] ELSE schedule[j]
Ahead(j, k) ==
  IF Mutant = "ignore_priority" THEN SortKey(j) < SortKey(k)
  ELSE IF Mutant = "newest_first" THEN \/ priority[j] < priority[k]
                                       \/ priority[j] = priority[k] /\ SortKey(j) > SortKey(k)
  ELSE \/ priority[j] < priority[k]
       \/ priority[j] = priority[k] /\ SortKey(j) < SortKey(k)

VARIABLE mine

vars == << now, priority, created, schedule, queue, paused, pauses, owner, 
           finished, retries, pc, mine >>

ProcSet == (Workers) \cup {"clock"} \cup {"pauser"} \cup {"unpauser"}

Init == (* Global variables *)
        /\ now = 0
        /\ priority \in [Jobs -> 0..1]
        /\ created = [j \in Jobs |-> 0]
        /\ schedule \in [Jobs -> 0..1]
        /\ queue \in [Jobs -> Queues]
        /\ paused = {}
        /\ pauses = 0
        /\ owner = [j \in Jobs |-> None]
        /\ finished = [j \in Jobs |-> FALSE]
        /\ retries = 0
        (* Process worker *)
        /\ mine = [self \in Workers |-> None]
        /\ pc = [self \in ProcSet |-> CASE self \in Workers -> "Take"
                                        [] self = "clock" -> "Tick"
                                        [] self = "pauser" -> "Pause"
                                        [] self = "unpauser" -> "Unpause"]

Take(self) == /\ pc[self] = "Take"
              /\ \E j \in Jobs:
                   /\ Candidate(self, j)
                   /\ ~\E k \in Jobs : Candidate(self, k) /\ Ahead(k, j)
                   /\ owner' = [owner EXCEPT ![j] = self]
                   /\ mine' = [mine EXCEPT ![self] = j]
              /\ pc' = [pc EXCEPT ![self] = "Finish"]
              /\ UNCHANGED << now, priority, created, schedule, queue, paused, 
                              pauses, finished, retries >>

Finish(self) == /\ pc[self] = "Finish"
                /\ \/ /\ finished' = [finished EXCEPT ![mine[self]] = TRUE]
                      /\ UNCHANGED <<schedule, retries>>
                   \/ /\ retries < MaxRetries /\ now < MaxNow
                      /\ schedule' = [schedule EXCEPT ![mine[self]] = now + 1]
                      /\ retries' = retries + 1
                      /\ UNCHANGED finished
                /\ owner' = [owner EXCEPT ![mine[self]] = None]
                /\ pc' = [pc EXCEPT ![self] = "Take"]
                /\ UNCHANGED << now, priority, created, queue, paused, pauses, 
                                mine >>

worker(self) == Take(self) \/ Finish(self)

Tick == /\ pc["clock"] = "Tick"
        /\ IF now < MaxNow
              THEN /\ now' = now + 1
                   /\ pc' = [pc EXCEPT !["clock"] = "Tick"]
              ELSE /\ pc' = [pc EXCEPT !["clock"] = "Done"]
                   /\ now' = now
        /\ UNCHANGED << priority, created, schedule, queue, paused, pauses, 
                        owner, finished, retries, mine >>

clock == Tick

Pause == /\ pc["pauser"] = "Pause"
         /\ \E q \in Queues:
              /\ pauses < 1 /\ q \notin paused
              /\ paused' = (paused \cup {q})
              /\ pauses' = pauses + 1
         /\ pc' = [pc EXCEPT !["pauser"] = "Done"]
         /\ UNCHANGED << now, priority, created, schedule, queue, owner, 
                         finished, retries, mine >>

pauser == Pause

Unpause == /\ pc["unpauser"] = "Unpause"
           /\ \E q \in paused:
                paused' = paused \ {q}
           /\ pc' = [pc EXCEPT !["unpauser"] = "Unpause"]
           /\ UNCHANGED << now, priority, created, schedule, queue, pauses, 
                           owner, finished, retries, mine >>

unpauser == Unpause

Next == clock \/ pauser \/ unpauser
           \/ (\E self \in Workers: worker(self))

Spec == /\ Init /\ [][Next]_vars
        /\ \A self \in Workers : WF_vars(worker(self))
        /\ WF_vars(clock)
        /\ WF_vars(unpauser)

\* END TRANSLATION 

FairSpec == Spec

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
