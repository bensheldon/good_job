-------------------------------- MODULE Cron --------------------------------
(* A design: several processes enqueue the jobs of one cron entry, each from
   its own timer. A process can restart and catch up on the times it missed,
   and cleanup deletes finished jobs. README.md maps each action to its Ruby
   method. The promises are in CronIdeal.tla. *)
EXTENDS Naturals, FiniteSets

CONSTANTS
  Procs,
  MaxNow,      \* how far the clock runs; the entry's times are 1..MaxNow
  Lag,         \* candidate: a timer that fires more than this late does not enqueue
  Grace,       \* cron_graceful_restart_period, in ticks
  Retention,   \* how long cleanup keeps a finished job, in ticks
  CanDisable,  \* the entry may be disabled in the dashboard
  MaxRestarts,
  Design,      \* "today" or "candidate"
  Mutant

Times == 1..MaxNow

VARIABLES
  now,
  row,       \* per time: the job's row: "none", "queued" or "finished"
  enq,       \* per time: how many jobs were ever enqueued for it
  next,      \* per process: the next time its timer will fire for
  catchup,   \* per process: the times it still has to try after a restart
  tried,     \* per time: a process tried to enqueue it while the entry was enabled
  enabled, toggles, restarts

vars == <<now, row, enq, next, catchup, tried, enabled, toggles, restarts>>

Init ==
  /\ now = 0
  /\ row = [t \in Times |-> "none"]
  /\ enq = [t \in Times |-> 0]
  /\ next = [p \in Procs |-> 1]
  /\ catchup = [p \in Procs |-> {}]
  /\ tried = [t \in Times |-> FALSE]
  /\ enabled = TRUE /\ toggles = 0 /\ restarts = 0

Tick ==
  /\ now < MaxNow /\ now' = now + 1
  /\ UNCHANGED <<row, enq, next, catchup, tried, enabled, toggles, restarts>>

\* CronEntry#enqueue(cron_at): an INSERT that the unique index on
\* (cron_key, cron_at) refuses when a row for that time exists.
Insert(t) ==
  IF enabled \/ Mutant = "ignore_disabled"
    THEN /\ tried' = [tried EXCEPT ![t] = tried[t] \/ enabled]
         /\ IF Mutant # "insert_fails" /\ (row[t] = "none" \/ Mutant = "no_unique_index")
              THEN /\ row' = [row EXCEPT ![t] = "queued"]
                   /\ enq' = [enq EXCEPT ![t] = enq[t] + 1]
              ELSE UNCHANGED <<row, enq>>
    ELSE UNCHANGED <<row, enq, tried>>

\* CronManager#create_task: the timer of a process fires for its next time.
\* The process's own clock decides, and a process that stalled fires late.
\* Today it enqueues however late it is.
Fire(p) ==
  /\ next[p] \in Times /\ next[p] <= now
  /\ IF Design = "candidate" /\ Mutant # "fire_however_late" /\ now - next[p] > Lag
       THEN UNCHANGED <<row, enq, tried>>
       ELSE Insert(next[p])
  /\ next' = [next EXCEPT ![p] = next[p] + 1]
  /\ UNCHANGED <<now, catchup, enabled, toggles, restarts>>

\* A process restarts. CronManager#create_graceful_tasks: it will try again
\* the times within the grace period that come after the newest job it can see.
Restart(p) ==
  /\ restarts < MaxRestarts /\ Grace > 0
  /\ LET seen == {t \in Times : t <= now /\ row[t] # "none"}
         last == IF seen = {} THEN 0 ELSE CHOOSE t \in seen : \A u \in seen : u <= t
     IN catchup' = [catchup EXCEPT ![p] = {t \in Times : t <= now /\ t + Grace >= now /\ t > last}]
  /\ next' = [next EXCEPT ![p] = now + 1]
  /\ restarts' = restarts + 1
  /\ UNCHANGED <<now, row, enq, tried, enabled, toggles>>

CatchUp(p) ==
  /\ catchup[p] # {}
  /\ \E t \in catchup[p] :
       /\ IF Design = "candidate" /\ Mutant # "fire_however_late" /\ now - t > Lag + Grace
            THEN UNCHANGED <<row, enq, tried>>
            ELSE Insert(t)
       /\ catchup' = [catchup EXCEPT ![p] = catchup[p] \ {t}]
  /\ UNCHANGED <<now, next, enabled, toggles, restarts>>

\* A worker performs the job.
Run(t) ==
  /\ row[t] = "queued"
  /\ row' = [row EXCEPT ![t] = "finished"]
  /\ UNCHANGED <<now, enq, next, catchup, tried, enabled, toggles, restarts>>

\* cleanup_preserved_jobs: a finished job that is old enough is deleted.
\* Today only the retention setting decides. The candidate also keeps the
\* row of a cron job for as long as a process may still try its time: the
\* lag it allows a timer, plus the grace period.
Cleanup(t) ==
  /\ row[t] = "finished"
  /\ t + Retention <= now
  /\ Design = "candidate" /\ Mutant # "delete_cron_rows" => t + Lag + Grace < now
  /\ row' = [row EXCEPT ![t] = "none"]
  /\ UNCHANGED <<now, enq, next, catchup, tried, enabled, toggles, restarts>>

\* The dashboard disables or enables the entry.
Toggle ==
  /\ CanDisable /\ toggles < 2
  /\ enabled' = ~enabled /\ toggles' = toggles + 1
  /\ UNCHANGED <<now, row, enq, next, catchup, tried, restarts>>

Work == \E p \in Procs : Fire(p) \/ CatchUp(p)
Next == \/ Work \/ Tick \/ Toggle
        \/ \E p \in Procs : Restart(p)
        \/ \E t \in Times : Run(t) \/ Cleanup(t)
Spec == Init /\ [][Next]_vars

Ideal == INSTANCE CronIdeal WITH
  enqueued <- enq,
  covered  <- tried

OnePerTime          == Ideal!OnePerTime
DisabledNotEnqueued == Ideal!DisabledNotEnqueued
EveryTimeGetsItsJob == Ideal!EveryTimeGetsItsJob

\* --- states that must be reachable, each stated as its denial ---

NeverEnqueued  == \A t \in Times : enq[t] = 0
NeverCleaned   == \A t \in Times : enq[t] > 0 => row[t] # "none"
NeverCaughtUp  == \A p \in Procs : catchup[p] = {}
=============================================================================
