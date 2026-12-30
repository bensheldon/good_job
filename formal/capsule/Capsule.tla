------------------------------ MODULE Capsule ------------------------------
(* A specification of how we expect GoodJob to work: one capsule starts its
   schedulers, runs tasks on their thread pools, reports its capacity, and
   shuts down or restarts. Written in PlusCal. README.md maps each step to
   its Ruby method. Its invariants and properties are at the top of the
   algorithm, in the define block. *)
EXTENDS Integers, Sequences, FiniteSets

CONSTANTS
  Schedulers,  \* the capsule's schedulers, one for each group of queues
  Max,         \* max_threads of each scheduler, which is also its max_queue
  MaxCache,    \* max_cache of each scheduler
  Jobs,        \* jobs that are ready when the capsule starts
  Callers,     \* threads that enqueue a job and then call create_thread
  Readers,     \* threads that read the capsule's stats
  Restarts,    \* how many times the capsule may restart
  Mutant       \* "none", or a deliberate break that some property must catch

\* The threads of each scheduler's pool. A pool never has more than Max.
Threads == {<<"thread", s, i>> : s \in Schedulers, i \in 1..Max}

(* --algorithm Capsule

variables
  \* the capsule: "new", "starting", "running", "stopping" or "stopped"
  phase = "new",
  restarts = 0,
  \* each scheduler: it has its thread pool, it is in Scheduler.instances,
  \* and its pool takes new tasks (executor.running?)
  ready = [s \in Schedulers |-> FALSE],
  visible = [s \in Schedulers |-> FALSE],
  open = [s \in Schedulers |-> FALSE],
  \* what each pool thread is doing: "none", a "job" task (look for a job and
  \* perform it) or a "house" task (warm_cache or cleanup). A thread with a
  \* task holds a database connection.
  task = [t \in Threads |-> "none"],
  \* tasks that wait in each pool's queue, and future tasks in its TimerSet
  queue = [s \in Schedulers |-> <<>>],
  cache = [s \in Schedulers |-> 0],
  \* ready jobs in the database, and jobs performed
  jobs = Jobs,
  performed = 0,
  \* tasks that hold a database connection outside the pools
  outside = 0,
  \* a thread started a task after its pool stopped taking tasks
  late = FALSE,
  \* a reader called a method on a scheduler that was not ready
  crashed = FALSE,
  \* the last stats that a reader got for one scheduler, and how many of that
  \* scheduler's threads had a task at that moment
  seen = [active |-> 0, available |-> Max, busy |-> 0],
  \* idle? said true while a thread had a task
  idleWrong = FALSE;

define
  \* ==========================================================================
  \* INVARIANTS AND PROPERTIES. They state the properties in README.md, "capsule".
  \* Each must hold in every order of the steps below, in every model.
  \* ==========================================================================

  \* A scheduler that other threads can find is ready to be used.
  VisibleIsReady == \A s \in Schedulers : visible[s] => ready[s]

  \* No thread fails because it used a scheduler that was not ready.
  NoCrash == ~crashed

  \* The capsule's tasks hold at most one database connection for each thread
  \* of its schedulers. Every kind of task counts.
  ConnectionLimit ==
    Cardinality({t \in Threads : task[t] # "none"}) + outside <= Max * Cardinality(Schedulers)

  \* A scheduler keeps at most max_cache future tasks.
  CacheBounded == \A s \in Schedulers : cache[s] <= MaxCache

  \* Once a scheduler is asked to shut down, none of its threads starts a task.
  NoTaskAfterShutdown == ~late

  \* A capsule that has shut down has no task, running, waiting or in the future.
  StoppedIsIdle ==
    phase = "stopped" =>
      /\ \A t \in Threads : task[t] = "none"
      /\ \A s \in Schedulers : Len(queue[s]) = 0 /\ cache[s] = 0

  \* A scheduler's stats count every thread that has a task, of any kind, as
  \* active, and nothing else. Active and available add up to max_threads.
  StatsAccurate ==
    /\ seen.active = seen.busy
    /\ seen.active + seen.available = Max
    /\ seen.available >= 0

  \* idle? is true only when no thread has a task.
  IdleMeansNoTasks == ~idleWrong

  \* A capsule that is asked to shut down finishes shutting down.
  EventuallyStopped == (phase = "stopping") ~> (phase = "stopped")

  \* Every ready job is performed in the end, unless the capsule is shut down.
  EventuallyPerformed == <>[](jobs = 0 \/ phase = "stopped")

  \* The type invariant: every variable holds the kind of value that it should.
  \* This is not from README.md. It is the customary first check of a TLA+
  \* specification, and it catches mistakes in the specification itself.
  TypeOK ==
    /\ phase \in {"new", "starting", "running", "stopping", "stopped"}
    /\ restarts \in 0..Restarts
    /\ ready \in [Schedulers -> BOOLEAN]
    /\ visible \in [Schedulers -> BOOLEAN]
    /\ open \in [Schedulers -> BOOLEAN]
    /\ task \in [Threads -> {"none", "job", "house"}]
    /\ \A s \in Schedulers : queue[s] \in Seq({"job", "house"}) /\ Len(queue[s]) <= Max
    /\ cache \in [Schedulers -> Nat]
    /\ jobs \in Nat /\ performed \in Nat /\ outside \in Nat
    /\ late \in BOOLEAN /\ crashed \in BOOLEAN /\ idleWrong \in BOOLEAN
    /\ seen \in [active : Int, available : Int, busy : Nat]

  \* --------------------------------------------------------------------------
  \* Helpers for the steps below.
  \* --------------------------------------------------------------------------

  Busy == {t \in Threads : task[t] # "none"}
  BusyIn(s) == {t \in Busy : t[2] = s}
  IdleIn(s) == {t \in Threads : t[2] = s /\ task[t] = "none"}

  \* stats[:active_threads]: max_threads minus ready_worker_count. A thread
  \* that has no task is ready.
  Active(s) ==
    IF Mutant = "count_queued"
    THEN Max - Cardinality(IdleIn(s)) + Len(queue[s])
    ELSE Max - Cardinality(IdleIn(s))

  \* Capsule#idle?, from MultiScheduler#stats
  ReportsIdle ==
    IF Mutant = "idle_jobs_only"
    THEN \A t \in Threads : task[t] # "job"
    ELSE \A s \in Schedulers : Active(s) = 0
end define;

\* The thread pool takes a task: a ready thread gets it at once, or else it
\* waits in the queue, or else it is discarded (fallback_policy: :discard).
macro Post(s, kind)
begin
  if open[s] then
    if IdleIn(s) # {} then
      with t \in IdleIn(s) do
        task[t] := kind;
      end with;
    elsif Len(queue[s]) < Max then
      queue[s] := Append(queue[s], kind);
    end if;
  end if;
end macro;

\* Capsule#start, #shutdown and #restart, called by the process that owns the
\* capsule. It may keep the capsule running, or shut it down.
fair process lifecycle = <<"lifecycle">>
variables building = {}, cur = "none";
begin
Start:
  phase := "starting";
  building := Schedulers;
Build:
  \* Scheduler#initialize: create_executor makes the thread pool, and then
  \* the scheduler adds itself to Scheduler.instances
  while building # {} do
    with s \in building do
      if Mutant = "register_first" then
        visible[s] := TRUE;
      else
        ready[s] := TRUE;
      end if;
      cur := s;
    end with;
  Build2:
    ready[cur] := TRUE;
    visible[cur] := TRUE;
    building := building \ {cur};
  end while;
Run:
  \* The pools take tasks, and warm_cache runs a task on each pool.
  phase := "running";
  open := [s \in Schedulers |-> TRUE];
  if Mutant = "house_outside" then
    outside := outside + Cardinality(Schedulers);
  else
    task := [t \in Threads |-> IF t[3] = 1 THEN "house" ELSE task[t]];
  end if;
Decide:
  either
    goto Finished;
  or
    skip;
  end either;
Stop:
  \* Scheduler#shutdown: the pool takes no new task, and the TimerSet and the
  \* waiting tasks are dropped.
  phase := "stopping";
  open := [s \in Schedulers |-> FALSE];
  cache := [s \in Schedulers |-> 0];
  if Mutant \notin {"run_queued", "keep_queue"} then
    queue := [s \in Schedulers |-> <<>>];
  end if;
Drain:
  \* wait_for_termination, with the default shutdown_timeout of -1
  if Mutant # "no_wait" then
    await Busy = {} /\ \A s \in Schedulers : queue[s] = <<>>;
  end if;
Stopped:
  phase := "stopped";
  if restarts < Restarts then
    \* Capsule#restart: start again. The new schedulers replace the old ones
    \* in one step here, and a reader that still holds an old scheduler finds
    \* it ready, so ready and visible stay TRUE.
    restarts := restarts + 1;
    goto Start;
  end if;
Finished:
  skip;
end process;

\* A thread of a scheduler's pool. It runs one task at a time.
fair process thread \in Threads
variable found = FALSE;
begin
Idle:
  await task[self] # "none";
Work:
  \* A job task is JobPerformer#next: it takes a ready job, if there is one,
  \* and performs it. A house task does its housekeeping.
  if task[self] = "job" /\ jobs > 0 then
    jobs := jobs - 1;
    performed := performed + 1;
    found := TRUE;
  else
    found := FALSE;
  end if;
Observe:
  \* task_observer, and the observers of warm_cache and cleanup, create the
  \* next task. After some jobs, the next task is cleanup.
  if task[self] = "house" then
    Post(self[2], "job");
  elsif found then
    either
      Post(self[2], "job");
    or
      Post(self[2], "house");
    end either;
  end if;
TakeNext:
  \* The thread takes a waiting task, or becomes ready.
  if queue[self[2]] # <<>> /\ (open[self[2]] \/ Mutant = "run_queued") then
    late := late \/ ~open[self[2]];
    task[self] := Head(queue[self[2]]);
    queue[self[2]] := Tail(queue[self[2]]);
    goto Work;
  else
    task[self] := "none";
    goto Idle;
  end if;
end process;

\* A thread that enqueues a job and calls create_thread, as the Notifier does
\* on NOTIFY. Or it enqueues a job for later, which goes in the TimerSet.
fair process caller \in {<<"caller", c>> : c \in Callers}
variable target = <<>>;
begin
Enqueue:
  either
    jobs := jobs + 1;
  or
    goto Schedule;
  end either;
Notify:
  \* Scheduler#create_thread: a task, if a thread is ready
  with s \in Schedulers do
    if IdleIn(s) # {} then
      Post(s, "job");
    end if;
  end with;
  goto CallerDone;
Schedule:
  \* Scheduler#create_thread with a future scheduled_at: a future task, if
  \* the TimerSet has room
  with s \in Schedulers do
    if open[s] /\ cache[s] < MaxCache then
      if Mutant = "cache_check_then_add" then
        target := <<s>>;
      else
        cache[s] := cache[s] + 1;
      end if;
    end if;
  end with;
Schedule2:
  if target # <<>> then
    cache[target[1]] := cache[target[1]] + 1;
  end if;
CallerDone:
  skip;
end process;

\* The TimerSet: a future task becomes due and goes to the pool.
fair process timer \in {<<"timer", s>> : s \in Schedulers}
begin
Fire:
  while TRUE do
    await cache[self[2]] > 0 /\ open[self[2]];
    cache[self[2]] := cache[self[2]] - 1;
    Post(self[2], "job");
  end while;
end process;

\* The Poller calls create_thread every poll_interval.
fair process poller = <<"poller">>
begin
Poll:
  while TRUE do
    await phase = "running" /\ Mutant # "no_poll";
    with s \in Schedulers do
      if IdleIn(s) # {} then
        Post(s, "job");
      end if;
    end with;
  end while;
end process;

\* Only in the mutant house_outside: housekeeping that runs on its own
\* thread, outside the pools, ends.
fair process extra = <<"extra">>
begin
Extra:
  while TRUE do
    await outside > 0;
    outside := outside - 1;
  end while;
end process;

\* A thread that reads stats: Process.process_state, and Capsule#idle?.
fair process reader \in {<<"reader", r>> : r \in Readers}
variable listed = {};
begin
List:
  \* Scheduler.instances
  listed := {s \in Schedulers : visible[s]};
Read:
  \* Scheduler#stats on each
  while listed # {} do
    with s \in listed do
      if ~ready[s] then
        crashed := TRUE;
      else
        seen := [active |-> Active(s), available |-> Max - Active(s), busy |-> Cardinality(BusyIn(s))];
      end if;
      listed := listed \ {s};
    end with;
  end while;
IdleCheck:
  if \A s \in Schedulers : ready[s] then
    idleWrong := idleWrong \/ (ReportsIdle /\ Busy # {});
  end if;
end process;

end algorithm; *)
\* BEGIN TRANSLATION (chksum(pcal) = "cdc5b699" /\ chksum(tla) = "2982cb94")
VARIABLES phase, restarts, ready, visible, open, task, queue, cache, jobs, 
          performed, outside, late, crashed, seen, idleWrong, pc

(* define statement *)
VisibleIsReady == \A s \in Schedulers : visible[s] => ready[s]


NoCrash == ~crashed



ConnectionLimit ==
  Cardinality({t \in Threads : task[t] # "none"}) + outside <= Max * Cardinality(Schedulers)


CacheBounded == \A s \in Schedulers : cache[s] <= MaxCache


NoTaskAfterShutdown == ~late


StoppedIsIdle ==
  phase = "stopped" =>
    /\ \A t \in Threads : task[t] = "none"
    /\ \A s \in Schedulers : Len(queue[s]) = 0 /\ cache[s] = 0



StatsAccurate ==
  /\ seen.active = seen.busy
  /\ seen.active + seen.available = Max
  /\ seen.available >= 0


IdleMeansNoTasks == ~idleWrong


EventuallyStopped == (phase = "stopping") ~> (phase = "stopped")


EventuallyPerformed == <>[](jobs = 0 \/ phase = "stopped")




TypeOK ==
  /\ phase \in {"new", "starting", "running", "stopping", "stopped"}
  /\ restarts \in 0..Restarts
  /\ ready \in [Schedulers -> BOOLEAN]
  /\ visible \in [Schedulers -> BOOLEAN]
  /\ open \in [Schedulers -> BOOLEAN]
  /\ task \in [Threads -> {"none", "job", "house"}]
  /\ \A s \in Schedulers : queue[s] \in Seq({"job", "house"}) /\ Len(queue[s]) <= Max
  /\ cache \in [Schedulers -> Nat]
  /\ jobs \in Nat /\ performed \in Nat /\ outside \in Nat
  /\ late \in BOOLEAN /\ crashed \in BOOLEAN /\ idleWrong \in BOOLEAN
  /\ seen \in [active : Int, available : Int, busy : Nat]





Busy == {t \in Threads : task[t] # "none"}
BusyIn(s) == {t \in Busy : t[2] = s}
IdleIn(s) == {t \in Threads : t[2] = s /\ task[t] = "none"}



Active(s) ==
  IF Mutant = "count_queued"
  THEN Max - Cardinality(IdleIn(s)) + Len(queue[s])
  ELSE Max - Cardinality(IdleIn(s))


ReportsIdle ==
  IF Mutant = "idle_jobs_only"
  THEN \A t \in Threads : task[t] # "job"
  ELSE \A s \in Schedulers : Active(s) = 0

VARIABLES building, cur, found, target, listed

vars == << phase, restarts, ready, visible, open, task, queue, cache, jobs, 
           performed, outside, late, crashed, seen, idleWrong, pc, building, 
           cur, found, target, listed >>

ProcSet == {<<"lifecycle">>} \cup (Threads) \cup ({<<"caller", c>> : c \in Callers}) \cup ({<<"timer", s>> : s \in Schedulers}) \cup {<<"poller">>} \cup {<<"extra">>} \cup ({<<"reader", r>> : r \in Readers})

Init == (* Global variables *)
        /\ phase = "new"
        /\ restarts = 0
        /\ ready = [s \in Schedulers |-> FALSE]
        /\ visible = [s \in Schedulers |-> FALSE]
        /\ open = [s \in Schedulers |-> FALSE]
        /\ task = [t \in Threads |-> "none"]
        /\ queue = [s \in Schedulers |-> <<>>]
        /\ cache = [s \in Schedulers |-> 0]
        /\ jobs = Jobs
        /\ performed = 0
        /\ outside = 0
        /\ late = FALSE
        /\ crashed = FALSE
        /\ seen = [active |-> 0, available |-> Max, busy |-> 0]
        /\ idleWrong = FALSE
        (* Process lifecycle *)
        /\ building = {}
        /\ cur = "none"
        (* Process thread *)
        /\ found = [self \in Threads |-> FALSE]
        (* Process caller *)
        /\ target = [self \in {<<"caller", c>> : c \in Callers} |-> <<>>]
        (* Process reader *)
        /\ listed = [self \in {<<"reader", r>> : r \in Readers} |-> {}]
        /\ pc = [self \in ProcSet |-> CASE self = <<"lifecycle">> -> "Start"
                                        [] self \in Threads -> "Idle"
                                        [] self \in {<<"caller", c>> : c \in Callers} -> "Enqueue"
                                        [] self \in {<<"timer", s>> : s \in Schedulers} -> "Fire"
                                        [] self = <<"poller">> -> "Poll"
                                        [] self = <<"extra">> -> "Extra"
                                        [] self \in {<<"reader", r>> : r \in Readers} -> "List"]

Start == /\ pc[<<"lifecycle">>] = "Start"
         /\ phase' = "starting"
         /\ building' = Schedulers
         /\ pc' = [pc EXCEPT ![<<"lifecycle">>] = "Build"]
         /\ UNCHANGED << restarts, ready, visible, open, task, queue, cache, 
                         jobs, performed, outside, late, crashed, seen, 
                         idleWrong, cur, found, target, listed >>

Build == /\ pc[<<"lifecycle">>] = "Build"
         /\ IF building # {}
               THEN /\ \E s \in building:
                         /\ IF Mutant = "register_first"
                               THEN /\ visible' = [visible EXCEPT ![s] = TRUE]
                                    /\ ready' = ready
                               ELSE /\ ready' = [ready EXCEPT ![s] = TRUE]
                                    /\ UNCHANGED visible
                         /\ cur' = s
                    /\ pc' = [pc EXCEPT ![<<"lifecycle">>] = "Build2"]
               ELSE /\ pc' = [pc EXCEPT ![<<"lifecycle">>] = "Run"]
                    /\ UNCHANGED << ready, visible, cur >>
         /\ UNCHANGED << phase, restarts, open, task, queue, cache, jobs, 
                         performed, outside, late, crashed, seen, idleWrong, 
                         building, found, target, listed >>

Build2 == /\ pc[<<"lifecycle">>] = "Build2"
          /\ ready' = [ready EXCEPT ![cur] = TRUE]
          /\ visible' = [visible EXCEPT ![cur] = TRUE]
          /\ building' = building \ {cur}
          /\ pc' = [pc EXCEPT ![<<"lifecycle">>] = "Build"]
          /\ UNCHANGED << phase, restarts, open, task, queue, cache, jobs, 
                          performed, outside, late, crashed, seen, idleWrong, 
                          cur, found, target, listed >>

Run == /\ pc[<<"lifecycle">>] = "Run"
       /\ phase' = "running"
       /\ open' = [s \in Schedulers |-> TRUE]
       /\ IF Mutant = "house_outside"
             THEN /\ outside' = outside + Cardinality(Schedulers)
                  /\ task' = task
             ELSE /\ task' = [t \in Threads |-> IF t[3] = 1 THEN "house" ELSE task[t]]
                  /\ UNCHANGED outside
       /\ pc' = [pc EXCEPT ![<<"lifecycle">>] = "Decide"]
       /\ UNCHANGED << restarts, ready, visible, queue, cache, jobs, performed, 
                       late, crashed, seen, idleWrong, building, cur, found, 
                       target, listed >>

Decide == /\ pc[<<"lifecycle">>] = "Decide"
          /\ \/ /\ pc' = [pc EXCEPT ![<<"lifecycle">>] = "Finished"]
             \/ /\ TRUE
                /\ pc' = [pc EXCEPT ![<<"lifecycle">>] = "Stop"]
          /\ UNCHANGED << phase, restarts, ready, visible, open, task, queue, 
                          cache, jobs, performed, outside, late, crashed, seen, 
                          idleWrong, building, cur, found, target, listed >>

Stop == /\ pc[<<"lifecycle">>] = "Stop"
        /\ phase' = "stopping"
        /\ open' = [s \in Schedulers |-> FALSE]
        /\ cache' = [s \in Schedulers |-> 0]
        /\ IF Mutant \notin {"run_queued", "keep_queue"}
              THEN /\ queue' = [s \in Schedulers |-> <<>>]
              ELSE /\ TRUE
                   /\ queue' = queue
        /\ pc' = [pc EXCEPT ![<<"lifecycle">>] = "Drain"]
        /\ UNCHANGED << restarts, ready, visible, task, jobs, performed, 
                        outside, late, crashed, seen, idleWrong, building, cur, 
                        found, target, listed >>

Drain == /\ pc[<<"lifecycle">>] = "Drain"
         /\ IF Mutant # "no_wait"
               THEN /\ Busy = {} /\ \A s \in Schedulers : queue[s] = <<>>
               ELSE /\ TRUE
         /\ pc' = [pc EXCEPT ![<<"lifecycle">>] = "Stopped"]
         /\ UNCHANGED << phase, restarts, ready, visible, open, task, queue, 
                         cache, jobs, performed, outside, late, crashed, seen, 
                         idleWrong, building, cur, found, target, listed >>

Stopped == /\ pc[<<"lifecycle">>] = "Stopped"
           /\ phase' = "stopped"
           /\ IF restarts < Restarts
                 THEN /\ restarts' = restarts + 1
                      /\ pc' = [pc EXCEPT ![<<"lifecycle">>] = "Start"]
                 ELSE /\ pc' = [pc EXCEPT ![<<"lifecycle">>] = "Finished"]
                      /\ UNCHANGED restarts
           /\ UNCHANGED << ready, visible, open, task, queue, cache, jobs, 
                           performed, outside, late, crashed, seen, idleWrong, 
                           building, cur, found, target, listed >>

Finished == /\ pc[<<"lifecycle">>] = "Finished"
            /\ TRUE
            /\ pc' = [pc EXCEPT ![<<"lifecycle">>] = "Done"]
            /\ UNCHANGED << phase, restarts, ready, visible, open, task, queue, 
                            cache, jobs, performed, outside, late, crashed, 
                            seen, idleWrong, building, cur, found, target, 
                            listed >>

lifecycle == Start \/ Build \/ Build2 \/ Run \/ Decide \/ Stop \/ Drain
                \/ Stopped \/ Finished

Idle(self) == /\ pc[self] = "Idle"
              /\ task[self] # "none"
              /\ pc' = [pc EXCEPT ![self] = "Work"]
              /\ UNCHANGED << phase, restarts, ready, visible, open, task, 
                              queue, cache, jobs, performed, outside, late, 
                              crashed, seen, idleWrong, building, cur, found, 
                              target, listed >>

Work(self) == /\ pc[self] = "Work"
              /\ IF task[self] = "job" /\ jobs > 0
                    THEN /\ jobs' = jobs - 1
                         /\ performed' = performed + 1
                         /\ found' = [found EXCEPT ![self] = TRUE]
                    ELSE /\ found' = [found EXCEPT ![self] = FALSE]
                         /\ UNCHANGED << jobs, performed >>
              /\ pc' = [pc EXCEPT ![self] = "Observe"]
              /\ UNCHANGED << phase, restarts, ready, visible, open, task, 
                              queue, cache, outside, late, crashed, seen, 
                              idleWrong, building, cur, target, listed >>

Observe(self) == /\ pc[self] = "Observe"
                 /\ IF task[self] = "house"
                       THEN /\ IF open[(self[2])]
                                  THEN /\ IF IdleIn((self[2])) # {}
                                             THEN /\ \E t \in IdleIn((self[2])):
                                                       task' = [task EXCEPT ![t] = "job"]
                                                  /\ queue' = queue
                                             ELSE /\ IF Len(queue[(self[2])]) < Max
                                                        THEN /\ queue' = [queue EXCEPT ![(self[2])] = Append(queue[(self[2])], "job")]
                                                        ELSE /\ TRUE
                                                             /\ queue' = queue
                                                  /\ task' = task
                                  ELSE /\ TRUE
                                       /\ UNCHANGED << task, queue >>
                       ELSE /\ IF found[self]
                                  THEN /\ \/ /\ IF open[(self[2])]
                                                   THEN /\ IF IdleIn((self[2])) # {}
                                                              THEN /\ \E t \in IdleIn((self[2])):
                                                                        task' = [task EXCEPT ![t] = "job"]
                                                                   /\ queue' = queue
                                                              ELSE /\ IF Len(queue[(self[2])]) < Max
                                                                         THEN /\ queue' = [queue EXCEPT ![(self[2])] = Append(queue[(self[2])], "job")]
                                                                         ELSE /\ TRUE
                                                                              /\ queue' = queue
                                                                   /\ task' = task
                                                   ELSE /\ TRUE
                                                        /\ UNCHANGED << task, 
                                                                        queue >>
                                          \/ /\ IF open[(self[2])]
                                                   THEN /\ IF IdleIn((self[2])) # {}
                                                              THEN /\ \E t \in IdleIn((self[2])):
                                                                        task' = [task EXCEPT ![t] = "house"]
                                                                   /\ queue' = queue
                                                              ELSE /\ IF Len(queue[(self[2])]) < Max
                                                                         THEN /\ queue' = [queue EXCEPT ![(self[2])] = Append(queue[(self[2])], "house")]
                                                                         ELSE /\ TRUE
                                                                              /\ queue' = queue
                                                                   /\ task' = task
                                                   ELSE /\ TRUE
                                                        /\ UNCHANGED << task, 
                                                                        queue >>
                                  ELSE /\ TRUE
                                       /\ UNCHANGED << task, queue >>
                 /\ pc' = [pc EXCEPT ![self] = "TakeNext"]
                 /\ UNCHANGED << phase, restarts, ready, visible, open, cache, 
                                 jobs, performed, outside, late, crashed, seen, 
                                 idleWrong, building, cur, found, target, 
                                 listed >>

TakeNext(self) == /\ pc[self] = "TakeNext"
                  /\ IF queue[self[2]] # <<>> /\ (open[self[2]] \/ Mutant = "run_queued")
                        THEN /\ late' = (late \/ ~open[self[2]])
                             /\ task' = [task EXCEPT ![self] = Head(queue[self[2]])]
                             /\ queue' = [queue EXCEPT ![self[2]] = Tail(queue[self[2]])]
                             /\ pc' = [pc EXCEPT ![self] = "Work"]
                        ELSE /\ task' = [task EXCEPT ![self] = "none"]
                             /\ pc' = [pc EXCEPT ![self] = "Idle"]
                             /\ UNCHANGED << queue, late >>
                  /\ UNCHANGED << phase, restarts, ready, visible, open, cache, 
                                  jobs, performed, outside, crashed, seen, 
                                  idleWrong, building, cur, found, target, 
                                  listed >>

thread(self) == Idle(self) \/ Work(self) \/ Observe(self) \/ TakeNext(self)

Enqueue(self) == /\ pc[self] = "Enqueue"
                 /\ \/ /\ jobs' = jobs + 1
                       /\ pc' = [pc EXCEPT ![self] = "Notify"]
                    \/ /\ pc' = [pc EXCEPT ![self] = "Schedule"]
                       /\ jobs' = jobs
                 /\ UNCHANGED << phase, restarts, ready, visible, open, task, 
                                 queue, cache, performed, outside, late, 
                                 crashed, seen, idleWrong, building, cur, 
                                 found, target, listed >>

Notify(self) == /\ pc[self] = "Notify"
                /\ \E s \in Schedulers:
                     IF IdleIn(s) # {}
                        THEN /\ IF open[s]
                                   THEN /\ IF IdleIn(s) # {}
                                              THEN /\ \E t \in IdleIn(s):
                                                        task' = [task EXCEPT ![t] = "job"]
                                                   /\ queue' = queue
                                              ELSE /\ IF Len(queue[s]) < Max
                                                         THEN /\ queue' = [queue EXCEPT ![s] = Append(queue[s], "job")]
                                                         ELSE /\ TRUE
                                                              /\ queue' = queue
                                                   /\ task' = task
                                   ELSE /\ TRUE
                                        /\ UNCHANGED << task, queue >>
                        ELSE /\ TRUE
                             /\ UNCHANGED << task, queue >>
                /\ pc' = [pc EXCEPT ![self] = "CallerDone"]
                /\ UNCHANGED << phase, restarts, ready, visible, open, cache, 
                                jobs, performed, outside, late, crashed, seen, 
                                idleWrong, building, cur, found, target, 
                                listed >>

Schedule(self) == /\ pc[self] = "Schedule"
                  /\ \E s \in Schedulers:
                       IF open[s] /\ cache[s] < MaxCache
                          THEN /\ IF Mutant = "cache_check_then_add"
                                     THEN /\ target' = [target EXCEPT ![self] = <<s>>]
                                          /\ cache' = cache
                                     ELSE /\ cache' = [cache EXCEPT ![s] = cache[s] + 1]
                                          /\ UNCHANGED target
                          ELSE /\ TRUE
                               /\ UNCHANGED << cache, target >>
                  /\ pc' = [pc EXCEPT ![self] = "Schedule2"]
                  /\ UNCHANGED << phase, restarts, ready, visible, open, task, 
                                  queue, jobs, performed, outside, late, 
                                  crashed, seen, idleWrong, building, cur, 
                                  found, listed >>

Schedule2(self) == /\ pc[self] = "Schedule2"
                   /\ IF target[self] # <<>>
                         THEN /\ cache' = [cache EXCEPT ![target[self][1]] = cache[target[self][1]] + 1]
                         ELSE /\ TRUE
                              /\ cache' = cache
                   /\ pc' = [pc EXCEPT ![self] = "CallerDone"]
                   /\ UNCHANGED << phase, restarts, ready, visible, open, task, 
                                   queue, jobs, performed, outside, late, 
                                   crashed, seen, idleWrong, building, cur, 
                                   found, target, listed >>

CallerDone(self) == /\ pc[self] = "CallerDone"
                    /\ TRUE
                    /\ pc' = [pc EXCEPT ![self] = "Done"]
                    /\ UNCHANGED << phase, restarts, ready, visible, open, 
                                    task, queue, cache, jobs, performed, 
                                    outside, late, crashed, seen, idleWrong, 
                                    building, cur, found, target, listed >>

caller(self) == Enqueue(self) \/ Notify(self) \/ Schedule(self)
                   \/ Schedule2(self) \/ CallerDone(self)

Fire(self) == /\ pc[self] = "Fire"
              /\ cache[self[2]] > 0 /\ open[self[2]]
              /\ cache' = [cache EXCEPT ![self[2]] = cache[self[2]] - 1]
              /\ IF open[(self[2])]
                    THEN /\ IF IdleIn((self[2])) # {}
                               THEN /\ \E t \in IdleIn((self[2])):
                                         task' = [task EXCEPT ![t] = "job"]
                                    /\ queue' = queue
                               ELSE /\ IF Len(queue[(self[2])]) < Max
                                          THEN /\ queue' = [queue EXCEPT ![(self[2])] = Append(queue[(self[2])], "job")]
                                          ELSE /\ TRUE
                                               /\ queue' = queue
                                    /\ task' = task
                    ELSE /\ TRUE
                         /\ UNCHANGED << task, queue >>
              /\ pc' = [pc EXCEPT ![self] = "Fire"]
              /\ UNCHANGED << phase, restarts, ready, visible, open, jobs, 
                              performed, outside, late, crashed, seen, 
                              idleWrong, building, cur, found, target, listed >>

timer(self) == Fire(self)

Poll == /\ pc[<<"poller">>] = "Poll"
        /\ phase = "running" /\ Mutant # "no_poll"
        /\ \E s \in Schedulers:
             IF IdleIn(s) # {}
                THEN /\ IF open[s]
                           THEN /\ IF IdleIn(s) # {}
                                      THEN /\ \E t \in IdleIn(s):
                                                task' = [task EXCEPT ![t] = "job"]
                                           /\ queue' = queue
                                      ELSE /\ IF Len(queue[s]) < Max
                                                 THEN /\ queue' = [queue EXCEPT ![s] = Append(queue[s], "job")]
                                                 ELSE /\ TRUE
                                                      /\ queue' = queue
                                           /\ task' = task
                           ELSE /\ TRUE
                                /\ UNCHANGED << task, queue >>
                ELSE /\ TRUE
                     /\ UNCHANGED << task, queue >>
        /\ pc' = [pc EXCEPT ![<<"poller">>] = "Poll"]
        /\ UNCHANGED << phase, restarts, ready, visible, open, cache, jobs, 
                        performed, outside, late, crashed, seen, idleWrong, 
                        building, cur, found, target, listed >>

poller == Poll

Extra == /\ pc[<<"extra">>] = "Extra"
         /\ outside > 0
         /\ outside' = outside - 1
         /\ pc' = [pc EXCEPT ![<<"extra">>] = "Extra"]
         /\ UNCHANGED << phase, restarts, ready, visible, open, task, queue, 
                         cache, jobs, performed, late, crashed, seen, 
                         idleWrong, building, cur, found, target, listed >>

extra == Extra

List(self) == /\ pc[self] = "List"
              /\ listed' = [listed EXCEPT ![self] = {s \in Schedulers : visible[s]}]
              /\ pc' = [pc EXCEPT ![self] = "Read"]
              /\ UNCHANGED << phase, restarts, ready, visible, open, task, 
                              queue, cache, jobs, performed, outside, late, 
                              crashed, seen, idleWrong, building, cur, found, 
                              target >>

Read(self) == /\ pc[self] = "Read"
              /\ IF listed[self] # {}
                    THEN /\ \E s \in listed[self]:
                              /\ IF ~ready[s]
                                    THEN /\ crashed' = TRUE
                                         /\ seen' = seen
                                    ELSE /\ seen' = [active |-> Active(s), available |-> Max - Active(s), busy |-> Cardinality(BusyIn(s))]
                                         /\ UNCHANGED crashed
                              /\ listed' = [listed EXCEPT ![self] = listed[self] \ {s}]
                         /\ pc' = [pc EXCEPT ![self] = "Read"]
                    ELSE /\ pc' = [pc EXCEPT ![self] = "IdleCheck"]
                         /\ UNCHANGED << crashed, seen, listed >>
              /\ UNCHANGED << phase, restarts, ready, visible, open, task, 
                              queue, cache, jobs, performed, outside, late, 
                              idleWrong, building, cur, found, target >>

IdleCheck(self) == /\ pc[self] = "IdleCheck"
                   /\ IF \A s \in Schedulers : ready[s]
                         THEN /\ idleWrong' = (idleWrong \/ (ReportsIdle /\ Busy # {}))
                         ELSE /\ TRUE
                              /\ UNCHANGED idleWrong
                   /\ pc' = [pc EXCEPT ![self] = "Done"]
                   /\ UNCHANGED << phase, restarts, ready, visible, open, task, 
                                   queue, cache, jobs, performed, outside, 
                                   late, crashed, seen, building, cur, found, 
                                   target, listed >>

reader(self) == List(self) \/ Read(self) \/ IdleCheck(self)

Next == lifecycle \/ poller \/ extra
           \/ (\E self \in Threads: thread(self))
           \/ (\E self \in {<<"caller", c>> : c \in Callers}: caller(self))
           \/ (\E self \in {<<"timer", s>> : s \in Schedulers}: timer(self))
           \/ (\E self \in {<<"reader", r>> : r \in Readers}: reader(self))

Spec == /\ Init /\ [][Next]_vars
        /\ WF_vars(lifecycle)
        /\ \A self \in Threads : WF_vars(thread(self))
        /\ \A self \in {<<"caller", c>> : c \in Callers} : WF_vars(caller(self))
        /\ \A self \in {<<"timer", s>> : s \in Schedulers} : WF_vars(timer(self))
        /\ WF_vars(poller)
        /\ WF_vars(extra)
        /\ \A self \in {<<"reader", r>> : r \in Readers} : WF_vars(reader(self))

\* END TRANSLATION

FairSpec == Spec

\* --- states that must be reachable, each stated as its denial ---

NeverPerformed  == performed = 0
NeverQueued     == \A s \in Schedulers : Len(queue[s]) = 0
NeverCached     == \A s \in Schedulers : cache[s] = 0
NeverFull       == \A s \in Schedulers : IdleIn(s) # {}
NeverStopped    == phase # "stopped"
NeverRestarted  == restarts = 0
NeverReadBusy   == seen.busy = 0
=============================================================================
