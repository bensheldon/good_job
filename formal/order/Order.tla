-------------------------------- MODULE Order --------------------------------
(* A specification of how we expect GoodJob to work: workers dequeue jobs in the order of the dequeue query, while
   time passes, jobs retry, and a queue is paused. Written in PlusCal.
   README.md maps each step to its Ruby method. Its invariants and properties are at the top of
   the algorithm, in the define block. *)
EXTENDS Naturals, FiniteSets

CONSTANTS
  Jobs, None,
  MaxNow,      \* how far the clock runs
  MaxRetries,
  Mutant

Workers == {"w_all", "w_a"}
Queues  == {"a", "b"}
Works(w, q) == w = "w_all" \/ q = "a"

(* --algorithm Order

variables
  now = 0,
  priority \in [Jobs -> 0..1],
  schedule \in [Jobs -> 0..1],
  queue \in [Jobs -> Queues],
  paused = {}, pauses = 0,
  owner = [j \in Jobs |-> None],
  finished = [j \in Jobs |-> FALSE],
  retries = 0;

define
  \* ==========================================================================
  \* INVARIANTS AND PROPERTIES. They state the properties in README.md, "order".
  \* Each must hold in every order of the steps below, in every model.
  \* ==========================================================================

  \* The variables that the properties about steps watch.
  watched == <<now, priority, schedule, queue, paused, owner, finished>>

  \* The jobs that worker w could take right now.
  Takeable(w, j) ==
    /\ ~finished[j] /\ owner[j] = None
    /\ schedule[j] <= now
    /\ Works(w, queue[j]) /\ queue[j] \notin paused

  GoesBefore(j, k) == \/ priority[j] < priority[k]
                      \/ priority[j] = priority[k] /\ schedule[j] < schedule[k]

  Takes(w, j) == owner[j] = None /\ owner'[j] = w

  \* A job is not performed before its scheduled_at.
  NotBeforeScheduled == [][\A j \in Jobs, w \in Workers : Takes(w, j) => schedule[j] <= now]_watched

  \* A worker takes a job only from a queue that it is assigned to, and not from
  \* a paused queue.
  RightQueue == [][\A j \in Jobs, w \in Workers :
                     Takes(w, j) => Works(w, queue[j]) /\ queue[j] \notin paused]_watched

  \* A worker takes the job that goes first among those it could take: the
  \* smallest priority, and then the earliest scheduled_at.
  TakesFirst == [][\A j \in Jobs, w \in Workers :
                     Takes(w, j) => ~\E k \in Jobs : Takeable(w, k) /\ GoesBefore(k, j)]_watched

  \* Every job is finished in the end, as long as time passes and nothing stays paused.
  EventuallyAllFinished == <>(\A j \in Jobs : finished[j])

  \* The type invariant: every variable holds the kind of value that it should.
  \* This is not from README.md. It is the customary first check of a TLA+
  \* specification, and it catches mistakes in the specification itself.
  TypeOK ==
    /\ now \in 0..MaxNow
    /\ priority \in [Jobs -> 0..1]
    /\ schedule \in [Jobs -> 0..(MaxNow + 1)]
    /\ queue \in [Jobs -> Queues]
    /\ paused \subseteq Queues /\ pauses \in 0..1
    /\ owner \in [Jobs -> Workers \cup {None}]
    /\ finished \in [Jobs -> BOOLEAN]
    /\ retries \in 0..MaxRetries

  \* ==========================================================================
  \* Helpers for the steps below.
  \* ==========================================================================

  \* The WHERE of the dequeue query: unfinished, not claimed, only_scheduled,
  \* the worker's queues, exclude_paused.
  Candidate(w, j) ==
    /\ ~finished[j] /\ owner[j] = None
    /\ schedule[j] <= now \/ Mutant = "ignore_schedule"
    /\ Works(w, queue[j]) \/ Mutant = "ignore_queue"
    /\ queue[j] \notin paused \/ Mutant = "ignore_pause"

  \* The ORDER BY of the dequeue query (dequeueing_ordered): priority, and then
  \* scheduled_at.
  Ahead(j, k) ==
    IF Mutant = "ignore_priority" THEN schedule[j] < schedule[k]
    ELSE IF Mutant = "newest_first" THEN \/ priority[j] < priority[k]
                                         \/ priority[j] = priority[k] /\ schedule[j] > schedule[k]
    ELSE \/ priority[j] < priority[k]
         \/ priority[j] = priority[k] /\ schedule[j] < schedule[k]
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
\* BEGIN TRANSLATION (chksum(pcal) = "ce7d46cf" /\ chksum(tla) = "7eba81f1")
VARIABLES now, priority, schedule, queue, paused, pauses, owner, finished, 
          retries, pc

(* define statement *)
watched == <<now, priority, schedule, queue, paused, owner, finished>>


Takeable(w, j) ==
  /\ ~finished[j] /\ owner[j] = None
  /\ schedule[j] <= now
  /\ Works(w, queue[j]) /\ queue[j] \notin paused

GoesBefore(j, k) == \/ priority[j] < priority[k]
                    \/ priority[j] = priority[k] /\ schedule[j] < schedule[k]

Takes(w, j) == owner[j] = None /\ owner'[j] = w


NotBeforeScheduled == [][\A j \in Jobs, w \in Workers : Takes(w, j) => schedule[j] <= now]_watched



RightQueue == [][\A j \in Jobs, w \in Workers :
                   Takes(w, j) => Works(w, queue[j]) /\ queue[j] \notin paused]_watched



TakesFirst == [][\A j \in Jobs, w \in Workers :
                   Takes(w, j) => ~\E k \in Jobs : Takeable(w, k) /\ GoesBefore(k, j)]_watched


EventuallyAllFinished == <>(\A j \in Jobs : finished[j])




TypeOK ==
  /\ now \in 0..MaxNow
  /\ priority \in [Jobs -> 0..1]
  /\ schedule \in [Jobs -> 0..(MaxNow + 1)]
  /\ queue \in [Jobs -> Queues]
  /\ paused \subseteq Queues /\ pauses \in 0..1
  /\ owner \in [Jobs -> Workers \cup {None}]
  /\ finished \in [Jobs -> BOOLEAN]
  /\ retries \in 0..MaxRetries







Candidate(w, j) ==
  /\ ~finished[j] /\ owner[j] = None
  /\ schedule[j] <= now \/ Mutant = "ignore_schedule"
  /\ Works(w, queue[j]) \/ Mutant = "ignore_queue"
  /\ queue[j] \notin paused \/ Mutant = "ignore_pause"



Ahead(j, k) ==
  IF Mutant = "ignore_priority" THEN schedule[j] < schedule[k]
  ELSE IF Mutant = "newest_first" THEN \/ priority[j] < priority[k]
                                       \/ priority[j] = priority[k] /\ schedule[j] > schedule[k]
  ELSE \/ priority[j] < priority[k]
       \/ priority[j] = priority[k] /\ schedule[j] < schedule[k]

VARIABLE mine

vars == << now, priority, schedule, queue, paused, pauses, owner, finished, 
           retries, pc, mine >>

ProcSet == (Workers) \cup {"clock"} \cup {"pauser"} \cup {"unpauser"}

Init == (* Global variables *)
        /\ now = 0
        /\ priority \in [Jobs -> 0..1]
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
              /\ UNCHANGED << now, priority, schedule, queue, paused, pauses, 
                              finished, retries >>

Finish(self) == /\ pc[self] = "Finish"
                /\ \/ /\ finished' = [finished EXCEPT ![mine[self]] = TRUE]
                      /\ UNCHANGED <<schedule, retries>>
                   \/ /\ retries < MaxRetries /\ now < MaxNow
                      /\ schedule' = [schedule EXCEPT ![mine[self]] = now + 1]
                      /\ retries' = retries + 1
                      /\ UNCHANGED finished
                /\ owner' = [owner EXCEPT ![mine[self]] = None]
                /\ pc' = [pc EXCEPT ![self] = "Take"]
                /\ UNCHANGED << now, priority, queue, paused, pauses, mine >>

worker(self) == Take(self) \/ Finish(self)

Tick == /\ pc["clock"] = "Tick"
        /\ IF now < MaxNow
              THEN /\ now' = now + 1
                   /\ pc' = [pc EXCEPT !["clock"] = "Tick"]
              ELSE /\ pc' = [pc EXCEPT !["clock"] = "Done"]
                   /\ now' = now
        /\ UNCHANGED << priority, schedule, queue, paused, pauses, owner, 
                        finished, retries, mine >>

clock == Tick

Pause == /\ pc["pauser"] = "Pause"
         /\ \E q \in Queues:
              /\ pauses < 1 /\ q \notin paused
              /\ paused' = (paused \cup {q})
              /\ pauses' = pauses + 1
         /\ pc' = [pc EXCEPT !["pauser"] = "Done"]
         /\ UNCHANGED << now, priority, schedule, queue, owner, finished, 
                         retries, mine >>

pauser == Pause

Unpause == /\ pc["unpauser"] = "Unpause"
           /\ \E q \in paused:
                paused' = paused \ {q}
           /\ pc' = [pc EXCEPT !["unpauser"] = "Unpause"]
           /\ UNCHANGED << now, priority, schedule, queue, pauses, owner, 
                           finished, retries, mine >>

unpauser == Unpause

Next == clock \/ pauser \/ unpauser
           \/ (\E self \in Workers: worker(self))

Spec == /\ Init /\ [][Next]_vars
        /\ \A self \in Workers : WF_vars(worker(self))
        /\ WF_vars(clock)
        /\ WF_vars(unpauser)

\* END TRANSLATION 

FairSpec == Spec

\* --- states that must be reachable, each stated as its denial ---

NeverRetried   == retries = 0
NeverAllDone   == \E j \in Jobs : ~finished[j]
NeverTwoOwned  == Cardinality({j \in Jobs : owner[j] # None}) <= 1
=============================================================================
