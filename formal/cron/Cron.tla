-------------------------------- MODULE Cron --------------------------------
(* A specification of how we expect GoodJob to work: several processes enqueue the jobs of one cron entry, each from
   its own timer. A process can restart and catch up on the times it missed,
   and cleanup deletes finished jobs. Written in PlusCal. README.md maps each
   step to its Ruby method. Its invariants and properties are at the top of
   the algorithm, in the define block. *)
EXTENDS Naturals, FiniteSets

CONSTANTS
  Procs,
  MaxNow,      \* how far the clock runs; the entry's times are 1..MaxNow
  Lag,         \* a timer that fires more than this late does not enqueue
  Grace,       \* cron_graceful_restart_period, in ticks
  Retention,   \* how long cleanup keeps a finished job, in ticks
  CanDisable,  \* the entry may be disabled in the dashboard
  MaxRestarts,
  Mutant

Times == 1..MaxNow

(* --algorithm Cron

variables
  now = 0,
  row = [t \in Times |-> "none"],     \* each time's job row: "none", "queued" or "finished"
  enq = [t \in Times |-> 0],          \* how many jobs were ever enqueued for each time
  tried = [t \in Times |-> FALSE],    \* a process tried it while the entry was enabled
  next = [p \in Procs |-> 1],         \* the next time each process's timer fires for
  catchup = [p \in Procs |-> {}],     \* the times each process still has to try after a restart
  enabled = TRUE, toggles = 0, restarts = 0;

define
  \* ==========================================================================
  \* INVARIANTS AND PROPERTIES. They state the properties in README.md, "cron".
  \* Each must hold in every order of the steps below, in every model.
  \* ==========================================================================

  \* The variables that the properties about steps watch.
  watched == <<enq, enabled>>

  \* One job per entry and time, however many processes have cron enabled.
  OnePerTime == \A t \in Times : enq[t] <= 1

  \* A disabled entry is not enqueued, by any process.
  DisabledNotEnqueued == [][\A t \in Times : enq'[t] > enq[t] => enabled]_watched

  \* Every time of an enabled entry gets its job, if a cron process tried it.
  EveryTimeGetsItsJob == \A t \in Times : tried[t] => enq[t] >= 1

  \* The type invariant: every variable holds the kind of value that it should.
  \* This is not from README.md. It is the customary first check of a TLA+
  \* specification, and it catches mistakes in the specification itself.
  TypeOK ==
    /\ now \in 0..MaxNow
    /\ row \in [Times -> {"none", "queued", "finished"}]
    /\ enq \in [Times -> Nat]
    /\ tried \in [Times -> BOOLEAN]
    /\ next \in [Procs -> 1..(MaxNow + 1)]
    /\ catchup \in [Procs -> SUBSET Times]
    /\ enabled \in BOOLEAN /\ toggles \in 0..2 /\ restarts \in 0..MaxRestarts

  \* ==========================================================================
  \* Helpers for the steps below.
  \* ==========================================================================

  \* The newest time that has a job, as a restarting process sees it.
  LastSeen ==
    LET seen == {t \in Times : t <= now /\ row[t] # "none"}
    IN IF seen = {} THEN 0 ELSE CHOOSE t \in seen : \A u \in seen : u <= t

  \* A timer that fires too late does not enqueue.
  TooLate(t, allowed) ==
    Mutant # "fire_however_late" /\ now - t > allowed
end define;

\* CronEntry#enqueue(cron_at): an INSERT that the unique index on
\* (cron_key, cron_at) refuses when a row for that time exists.
macro insert(t) begin
  if enabled \/ Mutant = "ignore_disabled" then
    tried[t] := tried[t] \/ enabled;
    if Mutant # "insert_fails" /\ (row[t] = "none" \/ Mutant = "no_unique_index") then
      row[t] := "queued";
      enq[t] := enq[t] + 1;
    end if;
  end if;
end macro;

\* A process with cron enabled.
process cron \in Procs
begin
Run:
  while TRUE do
    either
      \* CronManager#create_task: the timer fires for its next time. The
      \* process's own clock decides, and a process that stalled fires late.
      await next[self] \in Times /\ next[self] <= now;
      if ~TooLate(next[self], Lag) then
        insert(next[self]);
      end if;
      next[self] := next[self] + 1;
    or
      \* The process restarts. CronManager#create_graceful_tasks: it will try
      \* again the times within the grace period that come after the newest
      \* job it can see.
      await restarts < MaxRestarts /\ Grace > 0;
      catchup[self] := {t \in Times : t <= now /\ t + Grace >= now /\ t > LastSeen};
      next[self] := now + 1;
      restarts := restarts + 1;
    or
      \* It tries one of those times.
      with t \in catchup[self] do
        if ~TooLate(t, Lag + Grace) then
          insert(t);
        end if;
        catchup[self] := catchup[self] \ {t};
      end with;
    end either;
  end while;
end process;

\* Time passes.
process clock = "clock"
begin
Tick:
  while now < MaxNow do
    now := now + 1;
  end while;
end process;

\* A worker performs a cron job.
process worker = "worker"
begin
Perform:
  while TRUE do
    with t \in Times do
      await row[t] = "queued";
      row[t] := "finished";
    end with;
  end while;
end process;

\* cleanup_preserved_jobs: a finished job that is old enough is deleted. The
\* row of a cron job is also kept for as long as a process may still try its
\* time: the lag that a timer is allowed, plus the grace period.
process cleanup = "cleanup"
begin
Clean:
  while TRUE do
    with t \in Times do
      await row[t] = "finished" /\ t + Retention <= now;
      await Mutant # "delete_cron_rows" => t + Lag + Grace < now;
      row[t] := "none";
    end with;
  end while;
end process;

\* The dashboard disables or enables the entry.
process dashboard = "dashboard"
begin
Toggle:
  while TRUE do
    await CanDisable /\ toggles < 2;
    enabled := ~enabled;
    toggles := toggles + 1;
  end while;
end process;

end algorithm; *)
\* BEGIN TRANSLATION (chksum(pcal) = "34f929dd" /\ chksum(tla) = "3fcf12f7")
VARIABLES now, row, enq, tried, next, catchup, enabled, toggles, restarts, pc

(* define statement *)
watched == <<enq, enabled>>


OnePerTime == \A t \in Times : enq[t] <= 1


DisabledNotEnqueued == [][\A t \in Times : enq'[t] > enq[t] => enabled]_watched


EveryTimeGetsItsJob == \A t \in Times : tried[t] => enq[t] >= 1




TypeOK ==
  /\ now \in 0..MaxNow
  /\ row \in [Times -> {"none", "queued", "finished"}]
  /\ enq \in [Times -> Nat]
  /\ tried \in [Times -> BOOLEAN]
  /\ next \in [Procs -> 1..(MaxNow + 1)]
  /\ catchup \in [Procs -> SUBSET Times]
  /\ enabled \in BOOLEAN /\ toggles \in 0..2 /\ restarts \in 0..MaxRestarts






LastSeen ==
  LET seen == {t \in Times : t <= now /\ row[t] # "none"}
  IN IF seen = {} THEN 0 ELSE CHOOSE t \in seen : \A u \in seen : u <= t


TooLate(t, allowed) ==
  Mutant # "fire_however_late" /\ now - t > allowed


vars == << now, row, enq, tried, next, catchup, enabled, toggles, restarts, 
           pc >>

ProcSet == (Procs) \cup {"clock"} \cup {"worker"} \cup {"cleanup"} \cup {"dashboard"}

Init == (* Global variables *)
        /\ now = 0
        /\ row = [t \in Times |-> "none"]
        /\ enq = [t \in Times |-> 0]
        /\ tried = [t \in Times |-> FALSE]
        /\ next = [p \in Procs |-> 1]
        /\ catchup = [p \in Procs |-> {}]
        /\ enabled = TRUE
        /\ toggles = 0
        /\ restarts = 0
        /\ pc = [self \in ProcSet |-> CASE self \in Procs -> "Run"
                                        [] self = "clock" -> "Tick"
                                        [] self = "worker" -> "Perform"
                                        [] self = "cleanup" -> "Clean"
                                        [] self = "dashboard" -> "Toggle"]

Run(self) == /\ pc[self] = "Run"
             /\ \/ /\ next[self] \in Times /\ next[self] <= now
                   /\ IF ~TooLate(next[self], Lag)
                         THEN /\ IF enabled \/ Mutant = "ignore_disabled"
                                    THEN /\ tried' = [tried EXCEPT ![(next[self])] = tried[(next[self])] \/ enabled]
                                         /\ IF Mutant # "insert_fails" /\ (row[(next[self])] = "none" \/ Mutant = "no_unique_index")
                                               THEN /\ row' = [row EXCEPT ![(next[self])] = "queued"]
                                                    /\ enq' = [enq EXCEPT ![(next[self])] = enq[(next[self])] + 1]
                                               ELSE /\ TRUE
                                                    /\ UNCHANGED << row, enq >>
                                    ELSE /\ TRUE
                                         /\ UNCHANGED << row, enq, tried >>
                         ELSE /\ TRUE
                              /\ UNCHANGED << row, enq, tried >>
                   /\ next' = [next EXCEPT ![self] = next[self] + 1]
                   /\ UNCHANGED <<catchup, restarts>>
                \/ /\ restarts < MaxRestarts /\ Grace > 0
                   /\ catchup' = [catchup EXCEPT ![self] = {t \in Times : t <= now /\ t + Grace >= now /\ t > LastSeen}]
                   /\ next' = [next EXCEPT ![self] = now + 1]
                   /\ restarts' = restarts + 1
                   /\ UNCHANGED <<row, enq, tried>>
                \/ /\ \E t \in catchup[self]:
                        /\ IF ~TooLate(t, Lag + Grace)
                              THEN /\ IF enabled \/ Mutant = "ignore_disabled"
                                         THEN /\ tried' = [tried EXCEPT ![t] = tried[t] \/ enabled]
                                              /\ IF Mutant # "insert_fails" /\ (row[t] = "none" \/ Mutant = "no_unique_index")
                                                    THEN /\ row' = [row EXCEPT ![t] = "queued"]
                                                         /\ enq' = [enq EXCEPT ![t] = enq[t] + 1]
                                                    ELSE /\ TRUE
                                                         /\ UNCHANGED << row, 
                                                                         enq >>
                                         ELSE /\ TRUE
                                              /\ UNCHANGED << row, enq, tried >>
                              ELSE /\ TRUE
                                   /\ UNCHANGED << row, enq, tried >>
                        /\ catchup' = [catchup EXCEPT ![self] = catchup[self] \ {t}]
                   /\ UNCHANGED <<next, restarts>>
             /\ pc' = [pc EXCEPT ![self] = "Run"]
             /\ UNCHANGED << now, enabled, toggles >>

cron(self) == Run(self)

Tick == /\ pc["clock"] = "Tick"
        /\ IF now < MaxNow
              THEN /\ now' = now + 1
                   /\ pc' = [pc EXCEPT !["clock"] = "Tick"]
              ELSE /\ pc' = [pc EXCEPT !["clock"] = "Done"]
                   /\ now' = now
        /\ UNCHANGED << row, enq, tried, next, catchup, enabled, toggles, 
                        restarts >>

clock == Tick

Perform == /\ pc["worker"] = "Perform"
           /\ \E t \in Times:
                /\ row[t] = "queued"
                /\ row' = [row EXCEPT ![t] = "finished"]
           /\ pc' = [pc EXCEPT !["worker"] = "Perform"]
           /\ UNCHANGED << now, enq, tried, next, catchup, enabled, toggles, 
                           restarts >>

worker == Perform

Clean == /\ pc["cleanup"] = "Clean"
         /\ \E t \in Times:
              /\ row[t] = "finished" /\ t + Retention <= now
              /\ Mutant # "delete_cron_rows" => t + Lag + Grace < now
              /\ row' = [row EXCEPT ![t] = "none"]
         /\ pc' = [pc EXCEPT !["cleanup"] = "Clean"]
         /\ UNCHANGED << now, enq, tried, next, catchup, enabled, toggles, 
                         restarts >>

cleanup == Clean

Toggle == /\ pc["dashboard"] = "Toggle"
          /\ CanDisable /\ toggles < 2
          /\ enabled' = ~enabled
          /\ toggles' = toggles + 1
          /\ pc' = [pc EXCEPT !["dashboard"] = "Toggle"]
          /\ UNCHANGED << now, row, enq, tried, next, catchup, restarts >>

dashboard == Toggle

Next == clock \/ worker \/ cleanup \/ dashboard
           \/ (\E self \in Procs: cron(self))

Spec == Init /\ [][Next]_vars

\* END TRANSLATION 

\* --- states that must be reachable, each stated as its denial ---

NeverEnqueued  == \A t \in Times : enq[t] = 0
NeverCleaned   == \A t \in Times : enq[t] > 0 => row[t] # "none"
NeverCaughtUp  == \A p \in Procs : catchup[p] = {}
=============================================================================
