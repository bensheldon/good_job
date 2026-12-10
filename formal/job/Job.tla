--------------------------------- MODULE Job ---------------------------------
(* A specification of how we expect GoodJob to work: how GoodJob workers claim, perform and release one job under each
   lock_strategy, written in PlusCal. A worker is a
   sequence of steps. Everything that happens to a worker from outside is a
   separate process. Its invariants and properties are at the top of
   the algorithm, in the define block. *)
EXTENDS Naturals, FiniteSets

CONSTANTS
  AdvisoryProcs, SkipLockedProcs, HybridProcs, None,
  AdvisoryHeartbeat, MaxCrashes, MaxStops, MaxFaults, MaxRetries,
  LeaseCanLapse, SessionCanDrop, JobSessionCanDrop,
  Mutant

Procs    == AdvisoryProcs \cup SkipLockedProcs \cup HybridProcs
RowProcs == SkipLockedProcs \cup HybridProcs

(* --algorithm Job

variables
  \* the job's row: good_jobs.finished_at, performed_at, locked_by_id
  finished = FALSE, performedAt = FALSE, lockedBy = None,
  \* the session that holds the advisory lock on the job
  advJob = None,
  \* each process: is it running, and its good_job_processes row
  alive   = [p \in Procs |-> TRUE],
  rec     = [p \in Procs |-> IF AdvisoryHeartbeat THEN "advisory" ELSE "heartbeat"],
  session = [p \in Procs |-> AdvisoryHeartbeat],  \* holds the advisory lock on its row
  fresh   = [p \in Procs |-> TRUE],               \* its heartbeat is recent
  flt     = [p \in Procs |-> FALSE],              \* a fault has hit it since it claimed
  halted  = [p \in Procs |-> FALSE],              \* it stopped in an orderly way
  \* good_job_executions: the runs so far, and what each row says
  runNo = 0, cur = [p \in Procs |-> 0],
  recRunning = {}, recInterrupted = {}, recCompleted = {}, done = {},
  crashes = 0, faults = 0, retries = 0;

define
  \* ==========================================================================
  \* INVARIANTS AND PROPERTIES. They state the properties in README.md, "job".
  \* Each must hold in every order of the steps below, in every model.
  \* ==========================================================================

  \* The variables that the properties about steps watch.
  watched == <<finished, retries, lockedBy, alive, pc>>

  \* The workers that are running the job's code.
  Performing == {p \in Procs : alive[p] /\ pc[p] = "Perform"}
  \* Of those, the ones that lost a connection or stalled since they claimed.
  Faulted == {p \in Procs : flt[p]}
  \* The runs that have an execution record.
  Recorded == recRunning \cup recInterrupted \cup recCompleted

  \* Without a fault, a job is performed by one worker at a time.
  OnePerformer == Cardinality(Performing \ Faulted) <= 1

  \* The database names the worker that is performing the job.
  OwnerNamed == \A w \in Performing \ Faulted : lockedBy = w

  \* Only the worker that the database names can finish the job or put it back.
  Fenced == [][finished' # finished \/ retries' # retries
                 => \E w \in Performing \ Performing' : lockedBy = w]_watched

  \* A finished job stays finished, and nobody starts performing it.
  FinishedIsFinal == [][finished => finished' /\ Performing' \subseteq Performing]_watched

  \* Every run of the job's code has an execution record, and only runs have one.
  RunsRecorded == Recorded = 1..runNo

  \* An execution record says that its run completed exactly when it did,
  \* whoever has the job by then.
  CompletionsRecorded == recCompleted = done

  \* A job is finished in the end, once faults stop and while a worker survives.
  EventuallyFinished == <>finished

  \* A best effort and not a property (see README.md), but something the specification does where it can:
  \* a process that stopped has released its job.
  StoppedOwnsNothing == \A p \in Procs : halted[p] => lockedBy # p

  \* The type invariant: every variable holds the kind of value that it should.
  \* This is not from README.md. It is the customary first check of a TLA+
  \* specification, and it catches mistakes in the specification itself.
  TypeOK ==
    /\ finished \in BOOLEAN /\ performedAt \in BOOLEAN
    /\ lockedBy \in Procs \cup {None} /\ advJob \in Procs \cup {None}
    /\ alive \in [Procs -> BOOLEAN] /\ session \in [Procs -> BOOLEAN]
    /\ fresh \in [Procs -> BOOLEAN] /\ flt \in [Procs -> BOOLEAN] /\ halted \in [Procs -> BOOLEAN]
    /\ rec \in [Procs -> {"none", "advisory", "heartbeat"}]
    /\ runNo \in Nat /\ cur \in [Procs -> 0..runNo]
    /\ recRunning \subseteq 1..runNo /\ recInterrupted \subseteq 1..runNo
    /\ recCompleted \subseteq 1..runNo /\ done \subseteq 1..runNo
    /\ crashes \in 0..MaxCrashes /\ faults \in 0..MaxFaults /\ retries \in 0..MaxRetries

  \* ==========================================================================
  \* Helpers for the steps below.
  \* ==========================================================================

  Inactive(p)   == \/ rec[p] = "advisory" /\ ~session[p]
                   \/ rec[p] = "heartbeat" /\ ~fresh[p]
  Healthy(p)    == rec[p] # "none" /\ ~Inactive(p)
  \* A claim is only written for a process that has its row, checked in the
  \* statement that writes the claim.
  Registered(p) == rec[p] # "none"
  \* Does the end of a run write its execution record as completed?
  WritesExecution(r, wroteJob) ==
    \/ r \in recRunning
    \/ /\ wroteJob \/ Mutant # "fenced_execution"
       /\ r \in recInterrupted
end define;

\* The first transaction of Job#perform: executions that a previous start left
\* unfinished are marked interrupted, and this run gets its own record.
macro start_run() begin
  recInterrupted := recInterrupted \cup (IF performedAt THEN recRunning ELSE {});
  recRunning := (IF performedAt THEN {} ELSE recRunning)
                  \cup (IF Mutant = "no_execution_record" THEN {} ELSE {runNo + 1});
  cur[self] := runNo + 1;
  runNo := runNo + 1;
  performedAt := TRUE;
end macro;

\* The end of Job#perform writes the execution.
macro end_run(wroteJob) begin
  done := done \cup {cur[self]};
  if WritesExecution(cur[self], wroteJob) then
    recCompleted := recCompleted \cup {cur[self]};
    recInterrupted := recInterrupted \ {cur[self]};
  end if;
  recRunning := recRunning \ {cur[self]};
end macro;

\* ---------------------------------------------------------------------------
\* A worker thread. Each label is one step: one statement or one transaction.
\* ---------------------------------------------------------------------------
fair process worker \in Procs
begin
Look:
  \* The dequeue query. :skiplocked and :hybrid claim the row in this statement.
  await alive[self] /\ ~finished;
  if self \in AdvisoryProcs then
    goto Lock;
  else
    await lockedBy = None \/ Mutant = "ignore_row_claim";
    await Registered(self);
    await self \in HybridProcs => advJob = None;
    lockedBy := self;
    if self \in HybridProcs then advJob := self; end if;
    flt[self] := flt[self] \/ ~Healthy(self);
    goto RowStart;
  end if;

Lock:
  \* :advisory: pg_try_advisory_lock. It does not look at locked_by_id.
  await alive[self];
  if advJob = None \/ Mutant = "ignore_advisory_lock" then
    advJob := self;
    flt[self] := flt[self] \/ ~Healthy(self);
  else
    goto Look;
  end if;

AdvisoryStart:
  \* :advisory: executable? reloads the row, then the execution is opened.
  \* The worker gives up unless its session still holds the advisory lock.
  await alive[self];
  if \/ finished /\ Mutant # "no_reload"
     \/ advJob # self \/ ~Registered(self) then
    if advJob = self then advJob := None; end if;
    goto Look;
  else
    if Mutant # "no_owner_write" then lockedBy := self; end if;
    start_run();
    goto Perform;
  end if;

RowStart:
  \* :skiplocked and :hybrid: the execution is opened, but only while the row
  \* still names this worker.
  await alive[self];
  if lockedBy # self then
    goto Unlock;
  else
    start_run();
  end if;

Perform:
  \* The job's code runs, and then save!, which is
  \* UPDATE ... WHERE id = ? AND locked_by_id is still mine.
  \* The execution is written whether or not the job was.
  await alive[self];
  with retry \in BOOLEAN do
    await retry => retries < MaxRetries;
    if Mutant # "unfenced" /\ lockedBy # self then
      end_run(FALSE);
    else
      end_run(TRUE);
      lockedBy := None;
      finished := ~retry;
      performedAt := IF retry THEN FALSE ELSE performedAt;
      retries := IF retry THEN retries + 1 ELSE retries;
    end if;
  end with;

Unlock:
  \* The advisory unlock when the claim block ends.
  await alive[self];
  if advJob = self then advJob := None; end if;
  flt[self] := ~Healthy(self);
  goto Look;
end process;

\* ---------------------------------------------------------------------------
\* What each process does besides its job.
\* ---------------------------------------------------------------------------

\* The heartbeat: Process#refresh, or the notifier registering again.
fair process heartbeat \in {<<"heartbeat", p>> : p \in Procs}
begin
Beat:
  while TRUE do
    await alive[self[2]];
    either
      await ~AdvisoryHeartbeat /\ (rec[self[2]] = "none" \/ ~fresh[self[2]]);
      rec[self[2]] := "heartbeat";
      fresh[self[2]] := TRUE;
    or
      await AdvisoryHeartbeat /\ ~session[self[2]];
      rec[self[2]] := "advisory";
      session[self[2]] := TRUE;
    end either;
    flt[self[2]] := flt[self[2]] /\ pc[self[2]] # "Look";
  end while;
end process;

\* Process.cleanup: release the jobs of a process that looks dead, then delete its row.
fair process cleanup \in {<<"cleanup", q>> : q \in Procs}
begin
Clean:
  while TRUE do
    with p \in Procs \ {self[2]} do
      await Mutant # "no_cleanup" /\ alive[self[2]] /\ Inactive(p);
      if lockedBy = p then lockedBy := None; end if;
      rec[p] := "none";
    end with;
  end while;
end process;

\* Time passes, and the heartbeat of a dead process becomes old.
fair process expiry \in {<<"expiry", p>> : p \in Procs}
begin
Expire:
  await ~alive[self[2]] /\ rec[self[2]] = "heartbeat" /\ fresh[self[2]];
  fresh[self[2]] := FALSE;
end process;

\* ---------------------------------------------------------------------------
\* What goes wrong. This process is not fair: faults happen, and then stop.
\* ---------------------------------------------------------------------------
process trouble = <<"trouble">>
begin
Trouble:
  while TRUE do
    with p \in Procs do
      await alive[p];
      either
        \* SIGKILL: the sessions close, so every advisory lock goes. The rows stay.
        await crashes < MaxCrashes;
        alive[p] := FALSE;
        session[p] := FALSE;
        if advJob = p then advJob := None; end if;
        crashes := crashes + 1;
      or
        \* SIGTERM, and the job outlasts shutdown_timeout. The process releases
        \* the job and deletes its row before it exits. That is a best effort:
        \* see README.md.
        await pc[p] \in {"AdvisoryStart", "RowStart", "Perform"};
        await Cardinality({q \in Procs : halted[q]}) < MaxStops;
        alive[p] := FALSE;
        session[p] := FALSE;
        halted[p] := TRUE;
        if advJob = p then advJob := None; end if;
        if Mutant # "stop_without_release" then
          if lockedBy = p then lockedBy := None; end if;
          rec[p] := "none";
        end if;
      or
        \* The process stalls for longer than its heartbeat allows.
        await LeaseCanLapse /\ faults < MaxFaults;
        await rec[p] = "heartbeat" /\ fresh[p];
        fresh[p] := FALSE;
        flt[p] := TRUE;
        faults := faults + 1;
      or
        \* The LISTEN connection is lost, and its advisory locks with it.
        await SessionCanDrop /\ faults < MaxFaults /\ session[p];
        session[p] := FALSE;
        flt[p] := TRUE;
        faults := faults + 1;
      or
        \* A worker thread's connection is lost in the middle of a job.
        await JobSessionCanDrop /\ faults < MaxFaults /\ pc[p] # "Look";
        if advJob = p then advJob := None; end if;
        flt[p] := TRUE;
        faults := faults + 1;
      end either;
    end with;
  end while;
end process;

end algorithm; *)
\* BEGIN TRANSLATION (chksum(pcal) = "98f8c9c1" /\ chksum(tla) = "19084c1c")
VARIABLES finished, performedAt, lockedBy, advJob, alive, rec, session, fresh, 
          flt, halted, runNo, cur, recRunning, recInterrupted, recCompleted, 
          done, crashes, faults, retries, pc

(* define statement *)
watched == <<finished, retries, lockedBy, alive, pc>>


Performing == {p \in Procs : alive[p] /\ pc[p] = "Perform"}

Faulted == {p \in Procs : flt[p]}

Recorded == recRunning \cup recInterrupted \cup recCompleted


OnePerformer == Cardinality(Performing \ Faulted) <= 1


OwnerNamed == \A w \in Performing \ Faulted : lockedBy = w


Fenced == [][finished' # finished \/ retries' # retries
               => \E w \in Performing \ Performing' : lockedBy = w]_watched


FinishedIsFinal == [][finished => finished' /\ Performing' \subseteq Performing]_watched


RunsRecorded == Recorded = 1..runNo



CompletionsRecorded == recCompleted = done


EventuallyFinished == <>finished



StoppedOwnsNothing == \A p \in Procs : halted[p] => lockedBy # p




TypeOK ==
  /\ finished \in BOOLEAN /\ performedAt \in BOOLEAN
  /\ lockedBy \in Procs \cup {None} /\ advJob \in Procs \cup {None}
  /\ alive \in [Procs -> BOOLEAN] /\ session \in [Procs -> BOOLEAN]
  /\ fresh \in [Procs -> BOOLEAN] /\ flt \in [Procs -> BOOLEAN] /\ halted \in [Procs -> BOOLEAN]
  /\ rec \in [Procs -> {"none", "advisory", "heartbeat"}]
  /\ runNo \in Nat /\ cur \in [Procs -> 0..runNo]
  /\ recRunning \subseteq 1..runNo /\ recInterrupted \subseteq 1..runNo
  /\ recCompleted \subseteq 1..runNo /\ done \subseteq 1..runNo
  /\ crashes \in 0..MaxCrashes /\ faults \in 0..MaxFaults /\ retries \in 0..MaxRetries





Inactive(p)   == \/ rec[p] = "advisory" /\ ~session[p]
                 \/ rec[p] = "heartbeat" /\ ~fresh[p]
Healthy(p)    == rec[p] # "none" /\ ~Inactive(p)


Registered(p) == rec[p] # "none"

WritesExecution(r, wroteJob) ==
  \/ r \in recRunning
  \/ /\ wroteJob \/ Mutant # "fenced_execution"
     /\ r \in recInterrupted


vars == << finished, performedAt, lockedBy, advJob, alive, rec, session, 
           fresh, flt, halted, runNo, cur, recRunning, recInterrupted, 
           recCompleted, done, crashes, faults, retries, pc >>

ProcSet == (Procs) \cup ({<<"heartbeat", p>> : p \in Procs}) \cup ({<<"cleanup", q>> : q \in Procs}) \cup ({<<"expiry", p>> : p \in Procs}) \cup {<<"trouble">>}

Init == (* Global variables *)
        /\ finished = FALSE
        /\ performedAt = FALSE
        /\ lockedBy = None
        /\ advJob = None
        /\ alive = [p \in Procs |-> TRUE]
        /\ rec = [p \in Procs |-> IF AdvisoryHeartbeat THEN "advisory" ELSE "heartbeat"]
        /\ session = [p \in Procs |-> AdvisoryHeartbeat]
        /\ fresh = [p \in Procs |-> TRUE]
        /\ flt = [p \in Procs |-> FALSE]
        /\ halted = [p \in Procs |-> FALSE]
        /\ runNo = 0
        /\ cur = [p \in Procs |-> 0]
        /\ recRunning = {}
        /\ recInterrupted = {}
        /\ recCompleted = {}
        /\ done = {}
        /\ crashes = 0
        /\ faults = 0
        /\ retries = 0
        /\ pc = [self \in ProcSet |-> CASE self \in Procs -> "Look"
                                        [] self \in {<<"heartbeat", p>> : p \in Procs} -> "Beat"
                                        [] self \in {<<"cleanup", q>> : q \in Procs} -> "Clean"
                                        [] self \in {<<"expiry", p>> : p \in Procs} -> "Expire"
                                        [] self = <<"trouble">> -> "Trouble"]

Look(self) == /\ pc[self] = "Look"
              /\ alive[self] /\ ~finished
              /\ IF self \in AdvisoryProcs
                    THEN /\ pc' = [pc EXCEPT ![self] = "Lock"]
                         /\ UNCHANGED << lockedBy, advJob, flt >>
                    ELSE /\ lockedBy = None \/ Mutant = "ignore_row_claim"
                         /\ Registered(self)
                         /\ self \in HybridProcs => advJob = None
                         /\ lockedBy' = self
                         /\ IF self \in HybridProcs
                               THEN /\ advJob' = self
                               ELSE /\ TRUE
                                    /\ UNCHANGED advJob
                         /\ flt' = [flt EXCEPT ![self] = flt[self] \/ ~Healthy(self)]
                         /\ pc' = [pc EXCEPT ![self] = "RowStart"]
              /\ UNCHANGED << finished, performedAt, alive, rec, session, 
                              fresh, halted, runNo, cur, recRunning, 
                              recInterrupted, recCompleted, done, crashes, 
                              faults, retries >>

Lock(self) == /\ pc[self] = "Lock"
              /\ alive[self]
              /\ IF advJob = None \/ Mutant = "ignore_advisory_lock"
                    THEN /\ advJob' = self
                         /\ flt' = [flt EXCEPT ![self] = flt[self] \/ ~Healthy(self)]
                         /\ pc' = [pc EXCEPT ![self] = "AdvisoryStart"]
                    ELSE /\ pc' = [pc EXCEPT ![self] = "Look"]
                         /\ UNCHANGED << advJob, flt >>
              /\ UNCHANGED << finished, performedAt, lockedBy, alive, rec, 
                              session, fresh, halted, runNo, cur, recRunning, 
                              recInterrupted, recCompleted, done, crashes, 
                              faults, retries >>

AdvisoryStart(self) == /\ pc[self] = "AdvisoryStart"
                       /\ alive[self]
                       /\ IF \/ finished /\ Mutant # "no_reload"
                             \/ advJob # self \/ ~Registered(self)
                             THEN /\ IF advJob = self
                                        THEN /\ advJob' = None
                                        ELSE /\ TRUE
                                             /\ UNCHANGED advJob
                                  /\ pc' = [pc EXCEPT ![self] = "Look"]
                                  /\ UNCHANGED << performedAt, lockedBy, runNo, 
                                                  cur, recRunning, 
                                                  recInterrupted >>
                             ELSE /\ IF Mutant # "no_owner_write"
                                        THEN /\ lockedBy' = self
                                        ELSE /\ TRUE
                                             /\ UNCHANGED lockedBy
                                  /\ recInterrupted' = (recInterrupted \cup (IF performedAt THEN recRunning ELSE {}))
                                  /\ recRunning' = (IF performedAt THEN {} ELSE recRunning)
                                                     \cup (IF Mutant = "no_execution_record" THEN {} ELSE {runNo + 1})
                                  /\ cur' = [cur EXCEPT ![self] = runNo + 1]
                                  /\ runNo' = runNo + 1
                                  /\ performedAt' = TRUE
                                  /\ pc' = [pc EXCEPT ![self] = "Perform"]
                                  /\ UNCHANGED advJob
                       /\ UNCHANGED << finished, alive, rec, session, fresh, 
                                       flt, halted, recCompleted, done, 
                                       crashes, faults, retries >>

RowStart(self) == /\ pc[self] = "RowStart"
                  /\ alive[self]
                  /\ IF lockedBy # self
                        THEN /\ pc' = [pc EXCEPT ![self] = "Unlock"]
                             /\ UNCHANGED << performedAt, runNo, cur, 
                                             recRunning, recInterrupted >>
                        ELSE /\ recInterrupted' = (recInterrupted \cup (IF performedAt THEN recRunning ELSE {}))
                             /\ recRunning' = (IF performedAt THEN {} ELSE recRunning)
                                                \cup (IF Mutant = "no_execution_record" THEN {} ELSE {runNo + 1})
                             /\ cur' = [cur EXCEPT ![self] = runNo + 1]
                             /\ runNo' = runNo + 1
                             /\ performedAt' = TRUE
                             /\ pc' = [pc EXCEPT ![self] = "Perform"]
                  /\ UNCHANGED << finished, lockedBy, advJob, alive, rec, 
                                  session, fresh, flt, halted, recCompleted, 
                                  done, crashes, faults, retries >>

Perform(self) == /\ pc[self] = "Perform"
                 /\ alive[self]
                 /\ \E retry \in BOOLEAN:
                      /\ retry => retries < MaxRetries
                      /\ IF Mutant # "unfenced" /\ lockedBy # self
                            THEN /\ done' = (done \cup {cur[self]})
                                 /\ IF WritesExecution(cur[self], FALSE)
                                       THEN /\ recCompleted' = (recCompleted \cup {cur[self]})
                                            /\ recInterrupted' = recInterrupted \ {cur[self]}
                                       ELSE /\ TRUE
                                            /\ UNCHANGED << recInterrupted, 
                                                            recCompleted >>
                                 /\ recRunning' = recRunning \ {cur[self]}
                                 /\ UNCHANGED << finished, performedAt, 
                                                 lockedBy, retries >>
                            ELSE /\ done' = (done \cup {cur[self]})
                                 /\ IF WritesExecution(cur[self], TRUE)
                                       THEN /\ recCompleted' = (recCompleted \cup {cur[self]})
                                            /\ recInterrupted' = recInterrupted \ {cur[self]}
                                       ELSE /\ TRUE
                                            /\ UNCHANGED << recInterrupted, 
                                                            recCompleted >>
                                 /\ recRunning' = recRunning \ {cur[self]}
                                 /\ lockedBy' = None
                                 /\ finished' = ~retry
                                 /\ performedAt' = IF retry THEN FALSE ELSE performedAt
                                 /\ retries' = IF retry THEN retries + 1 ELSE retries
                 /\ pc' = [pc EXCEPT ![self] = "Unlock"]
                 /\ UNCHANGED << advJob, alive, rec, session, fresh, flt, 
                                 halted, runNo, cur, crashes, faults >>

Unlock(self) == /\ pc[self] = "Unlock"
                /\ alive[self]
                /\ IF advJob = self
                      THEN /\ advJob' = None
                      ELSE /\ TRUE
                           /\ UNCHANGED advJob
                /\ flt' = [flt EXCEPT ![self] = ~Healthy(self)]
                /\ pc' = [pc EXCEPT ![self] = "Look"]
                /\ UNCHANGED << finished, performedAt, lockedBy, alive, rec, 
                                session, fresh, halted, runNo, cur, recRunning, 
                                recInterrupted, recCompleted, done, crashes, 
                                faults, retries >>

worker(self) == Look(self) \/ Lock(self) \/ AdvisoryStart(self)
                   \/ RowStart(self) \/ Perform(self) \/ Unlock(self)

Beat(self) == /\ pc[self] = "Beat"
              /\ alive[self[2]]
              /\ \/ /\ ~AdvisoryHeartbeat /\ (rec[self[2]] = "none" \/ ~fresh[self[2]])
                    /\ rec' = [rec EXCEPT ![self[2]] = "heartbeat"]
                    /\ fresh' = [fresh EXCEPT ![self[2]] = TRUE]
                    /\ UNCHANGED session
                 \/ /\ AdvisoryHeartbeat /\ ~session[self[2]]
                    /\ rec' = [rec EXCEPT ![self[2]] = "advisory"]
                    /\ session' = [session EXCEPT ![self[2]] = TRUE]
                    /\ fresh' = fresh
              /\ flt' = [flt EXCEPT ![self[2]] = flt[self[2]] /\ pc[self[2]] # "Look"]
              /\ pc' = [pc EXCEPT ![self] = "Beat"]
              /\ UNCHANGED << finished, performedAt, lockedBy, advJob, alive, 
                              halted, runNo, cur, recRunning, recInterrupted, 
                              recCompleted, done, crashes, faults, retries >>

heartbeat(self) == Beat(self)

Clean(self) == /\ pc[self] = "Clean"
               /\ \E p \in Procs \ {self[2]}:
                    /\ Mutant # "no_cleanup" /\ alive[self[2]] /\ Inactive(p)
                    /\ IF lockedBy = p
                          THEN /\ lockedBy' = None
                          ELSE /\ TRUE
                               /\ UNCHANGED lockedBy
                    /\ rec' = [rec EXCEPT ![p] = "none"]
               /\ pc' = [pc EXCEPT ![self] = "Clean"]
               /\ UNCHANGED << finished, performedAt, advJob, alive, session, 
                               fresh, flt, halted, runNo, cur, recRunning, 
                               recInterrupted, recCompleted, done, crashes, 
                               faults, retries >>

cleanup(self) == Clean(self)

Expire(self) == /\ pc[self] = "Expire"
                /\ ~alive[self[2]] /\ rec[self[2]] = "heartbeat" /\ fresh[self[2]]
                /\ fresh' = [fresh EXCEPT ![self[2]] = FALSE]
                /\ pc' = [pc EXCEPT ![self] = "Done"]
                /\ UNCHANGED << finished, performedAt, lockedBy, advJob, alive, 
                                rec, session, flt, halted, runNo, cur, 
                                recRunning, recInterrupted, recCompleted, done, 
                                crashes, faults, retries >>

expiry(self) == Expire(self)

Trouble == /\ pc[<<"trouble">>] = "Trouble"
           /\ \E p \in Procs:
                /\ alive[p]
                /\ \/ /\ crashes < MaxCrashes
                      /\ alive' = [alive EXCEPT ![p] = FALSE]
                      /\ session' = [session EXCEPT ![p] = FALSE]
                      /\ IF advJob = p
                            THEN /\ advJob' = None
                            ELSE /\ TRUE
                                 /\ UNCHANGED advJob
                      /\ crashes' = crashes + 1
                      /\ UNCHANGED <<lockedBy, rec, fresh, flt, halted, faults>>
                   \/ /\ pc[p] \in {"AdvisoryStart", "RowStart", "Perform"}
                      /\ Cardinality({q \in Procs : halted[q]}) < MaxStops
                      /\ alive' = [alive EXCEPT ![p] = FALSE]
                      /\ session' = [session EXCEPT ![p] = FALSE]
                      /\ halted' = [halted EXCEPT ![p] = TRUE]
                      /\ IF advJob = p
                            THEN /\ advJob' = None
                            ELSE /\ TRUE
                                 /\ UNCHANGED advJob
                      /\ IF Mutant # "stop_without_release"
                            THEN /\ IF lockedBy = p
                                       THEN /\ lockedBy' = None
                                       ELSE /\ TRUE
                                            /\ UNCHANGED lockedBy
                                 /\ rec' = [rec EXCEPT ![p] = "none"]
                            ELSE /\ TRUE
                                 /\ UNCHANGED << lockedBy, rec >>
                      /\ UNCHANGED <<fresh, flt, crashes, faults>>
                   \/ /\ LeaseCanLapse /\ faults < MaxFaults
                      /\ rec[p] = "heartbeat" /\ fresh[p]
                      /\ fresh' = [fresh EXCEPT ![p] = FALSE]
                      /\ flt' = [flt EXCEPT ![p] = TRUE]
                      /\ faults' = faults + 1
                      /\ UNCHANGED <<lockedBy, advJob, alive, rec, session, halted, crashes>>
                   \/ /\ SessionCanDrop /\ faults < MaxFaults /\ session[p]
                      /\ session' = [session EXCEPT ![p] = FALSE]
                      /\ flt' = [flt EXCEPT ![p] = TRUE]
                      /\ faults' = faults + 1
                      /\ UNCHANGED <<lockedBy, advJob, alive, rec, fresh, halted, crashes>>
                   \/ /\ JobSessionCanDrop /\ faults < MaxFaults /\ pc[p] # "Look"
                      /\ IF advJob = p
                            THEN /\ advJob' = None
                            ELSE /\ TRUE
                                 /\ UNCHANGED advJob
                      /\ flt' = [flt EXCEPT ![p] = TRUE]
                      /\ faults' = faults + 1
                      /\ UNCHANGED <<lockedBy, alive, rec, session, fresh, halted, crashes>>
           /\ pc' = [pc EXCEPT ![<<"trouble">>] = "Trouble"]
           /\ UNCHANGED << finished, performedAt, runNo, cur, recRunning, 
                           recInterrupted, recCompleted, done, retries >>

trouble == Trouble

Next == trouble
           \/ (\E self \in Procs: worker(self))
           \/ (\E self \in {<<"heartbeat", p>> : p \in Procs}: heartbeat(self))
           \/ (\E self \in {<<"cleanup", q>> : q \in Procs}: cleanup(self))
           \/ (\E self \in {<<"expiry", p>> : p \in Procs}: expiry(self))

Spec == /\ Init /\ [][Next]_vars
        /\ \A self \in Procs : WF_vars(worker(self))
        /\ \A self \in {<<"heartbeat", p>> : p \in Procs} : WF_vars(heartbeat(self))
        /\ \A self \in {<<"cleanup", q>> : q \in Procs} : WF_vars(cleanup(self))
        /\ \A self \in {<<"expiry", p>> : p \in Procs} : WF_vars(expiry(self))

\* END TRANSLATION 

FairSpec == Spec

\* --- states that must be reachable, each stated as its denial ---

NeverFinished       == ~finished
NeverRetried        == retries = 0
NeverTwoPerformers  == Cardinality({p \in Procs : alive[p] /\ pc[p] = "Perform"}) <= 1
NeverTwoCompletions == Cardinality(done) <= 1 + retries
NeverStopped        == \A p \in Procs : ~halted[p]
NeverReleased       == [][lockedBy' = None => \E p \in Procs : pc[p] = "Perform" /\ pc'[p] = "Unlock"]_vars
=============================================================================
