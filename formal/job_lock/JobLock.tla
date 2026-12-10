------------------------------ MODULE JobLock ------------------------------
(* A design: how GoodJob workers claim, perform and release one job under
   each lock_strategy, with processes that crash, connections that drop,
   heartbeats that lapse, and the cleanup that recovers their jobs. One job
   and one worker thread per process. README.md maps each action to its
   Ruby method. The promises it is checked against are in JobIdeal.tla. *)
EXTENDS Naturals, FiniteSets

CONSTANTS
  AdvisoryProcs,      \* processes with lock_strategy = :advisory
  SkipLockedProcs,    \* ... = :skiplocked
  HybridProcs,        \* ... = :hybrid
  None,
  AdvisoryHeartbeat,  \* config.advisory_lock_heartbeat
  MaxCrashes,         \* how many processes may be killed
  MaxStops,           \* how many processes may be asked to stop while their job is still running
  MaxFaults,          \* how many of the faults below may happen
  MaxRetries,         \* how many executions may end in a retry
  LeaseCanLapse,      \* fault: a live process goes EXPIRED_INTERVAL without a heartbeat
  SessionCanDrop,     \* fault: the heartbeat connection dies under a live process
  JobSessionCanDrop,  \* fault: the connection of a worker thread dies and reconnects
  Design,             \* "today", or "candidate": see README.md
  Mutant              \* "none", or a deliberate break that some promise must catch

Procs    == AdvisoryProcs \cup SkipLockedProcs \cup HybridProcs
RowProcs == SkipLockedProcs \cup HybridProcs

VARIABLES
  finished, performedAt, lockedBy,  \* good_jobs.finished_at, performed_at, locked_by_id
  advJob,     \* session holding the advisory lock on the job, or None
  alive, pc,  \* per process: running?, and where its worker thread is
  rec,        \* per process: its good_job_processes row, by lock_type
  session,    \* per process: holds the advisory lock on its process row
  fresh,      \* per process: updated_at is within EXPIRED_INTERVAL
  flt,        \* per process: a fault has hit it since it claimed
  runNo, cur, \* runs of the job's code so far, and per process the run it is in
  recRunning, recInterrupted, recCompleted,  \* good_job_executions rows, by what they say
  done,       \* the runs that reached the end of perform
  halted,     \* per process: it stopped in an orderly way
  crashes, faults, retries

vars == <<finished, performedAt, lockedBy, advJob, alive, pc, rec, session,
          fresh, flt, runNo, cur, recRunning, recInterrupted, recCompleted, done,
          halted, crashes, faults, retries>>
ex   == <<runNo, cur, recRunning, recInterrupted, recCompleted, done>>
job  == <<finished, performedAt, lockedBy>>
proc == <<rec, session, fresh>>
cnt  == <<crashes, faults, halted>>

Init ==
  /\ finished = FALSE /\ performedAt = FALSE /\ lockedBy = None /\ advJob = None
  /\ alive = [p \in Procs |-> TRUE]
  /\ pc = [p \in Procs |-> "idle"]
  /\ rec = [p \in Procs |-> IF AdvisoryHeartbeat THEN "advisory" ELSE "heartbeat"]
  /\ session = [p \in Procs |-> AdvisoryHeartbeat]
  /\ fresh = [p \in Procs |-> TRUE]
  /\ flt = [p \in Procs |-> FALSE]
  /\ halted = [p \in Procs |-> FALSE]
  /\ runNo = 0 /\ cur = [p \in Procs |-> 0]
  /\ recRunning = {} /\ recInterrupted = {} /\ recCompleted = {} /\ done = {}
  /\ crashes = 0 /\ faults = 0 /\ retries = 0

Inactive(p) == \/ rec[p] = "advisory" /\ ~session[p]
               \/ rec[p] = "heartbeat" /\ ~fresh[p]
Healthy(p)  == rec[p] # "none" /\ ~Inactive(p)

\* The first transaction of perform: the executions a previous start left
\* unfinished are marked interrupted, and this run gets its own record.
StartRun(p) ==
  /\ runNo' = runNo + 1
  /\ cur' = [cur EXCEPT ![p] = runNo + 1]
  /\ recRunning' = (IF performedAt THEN {} ELSE recRunning)
                      \cup (IF Mutant = "no_execution_record" THEN {} ELSE {runNo + 1})
  /\ recInterrupted' = recInterrupted \cup (IF performedAt THEN recRunning ELSE {})
  /\ UNCHANGED <<recCompleted, done>>

\* The end of perform writes the execution. Today it is saved with the job, and
\* an execution that was marked interrupted keeps saying so. The candidate
\* always records the completion, whether or not it still has the job.
EndRun(p, wroteJob) ==
  LET r == cur[p]
      rewrite == Design = "candidate" /\ (wroteJob \/ Mutant # "fenced_execution")
      write   == r \in recRunning \/ (rewrite /\ r \in recInterrupted)
  IN /\ done' = done \cup {r}
     /\ recCompleted' = IF write THEN recCompleted \cup {r} ELSE recCompleted
     /\ recRunning' = recRunning \ {r}
     /\ recInterrupted' = IF write THEN recInterrupted \ {r} ELSE recInterrupted \cup (recRunning \cap {r})
     /\ UNCHANGED <<runNo, cur>>

\* Candidate: a claim is only written for a process that has its row, checked
\* in the statement that writes it. With cleanup releasing a process's claims
\* and deleting its row as one step, no claim is left without a process.
Registered(p) == Design = "candidate" => rec[p] # "none"

\* --- lock_strategy = :advisory ---

\* The dequeue query reads a snapshot in which the job is unfinished ...
AdvisoryPeek(p) ==
  /\ p \in AdvisoryProcs /\ alive[p] /\ pc[p] = "idle" /\ ~finished
  /\ pc' = [pc EXCEPT ![p] = "peeked"]
  /\ UNCHANGED <<ex, job, advJob, alive, proc, flt, cnt, retries>>

\* ... and then takes pg_try_advisory_lock. It does not look at locked_by_id.
AdvisoryClaim(p) ==
  /\ p \in AdvisoryProcs /\ alive[p] /\ pc[p] = "peeked"
  /\ IF advJob = None \/ Mutant = "ignore_advisory_lock"
       THEN /\ advJob' = p /\ pc' = [pc EXCEPT ![p] = "claimed"]
            /\ flt' = [flt EXCEPT ![p] = flt[p] \/ ~Healthy(p)]
       ELSE /\ pc' = [pc EXCEPT ![p] = "idle"] /\ UNCHANGED <<advJob, flt>>
  /\ UNCHANGED <<ex, job, alive, proc, cnt, retries>>

\* executable? reloads the row; then the transaction that opens the execution.
\* The candidate also gives up unless this session still holds the advisory lock.
AdvisoryStart(p) ==
  /\ p \in AdvisoryProcs /\ alive[p] /\ pc[p] = "claimed"
  /\ IF \/ finished /\ Mutant # "no_reload"
        \/ Design = "candidate" /\ (advJob # p \/ ~Registered(p))
       THEN /\ advJob' = IF advJob = p THEN None ELSE advJob
            /\ pc' = [pc EXCEPT ![p] = "idle"]
            /\ UNCHANGED <<job, ex>>
       ELSE /\ lockedBy' = IF Mutant = "no_owner_write" THEN lockedBy ELSE p
            /\ performedAt' = TRUE
            /\ pc' = [pc EXCEPT ![p] = "performing"]
            /\ StartRun(p)
            /\ UNCHANGED <<finished, advJob>>
  /\ UNCHANGED <<alive, proc, flt, cnt, retries>>

\* --- lock_strategy = :skiplocked and :hybrid ---

\* One statement: unfinished, locked_by_id IS NULL, FOR NO KEY UPDATE SKIP
\* LOCKED, and for :hybrid pg_try_advisory_lock; sets locked_by_id.
RowClaim(p) ==
  /\ p \in RowProcs /\ alive[p] /\ pc[p] = "idle"
  /\ ~finished
  /\ lockedBy = None \/ Mutant = "ignore_row_claim"
  /\ Registered(p)
  /\ p \in HybridProcs => advJob = None
  /\ lockedBy' = p
  /\ advJob' = IF p \in HybridProcs THEN p ELSE advJob
  /\ pc' = [pc EXCEPT ![p] = "claimed"]
  /\ flt' = [flt EXCEPT ![p] = flt[p] \/ ~Healthy(p)]
  /\ UNCHANGED <<ex, finished, performedAt, alive, proc, cnt, retries>>

\* perform(already_claimed: true): a second transaction. Today it does not
\* read the row again; the candidate starts only while it still has the claim.
RowStart(p) ==
  /\ p \in RowProcs /\ alive[p] /\ pc[p] = "claimed"
  /\ IF Design = "candidate" /\ lockedBy # p
       THEN pc' = [pc EXCEPT ![p] = "saved"] /\ UNCHANGED <<performedAt, ex>>
       ELSE performedAt' = TRUE /\ pc' = [pc EXCEPT ![p] = "performing"] /\ StartRun(p)
  /\ UNCHANGED <<finished, lockedBy, advJob, alive, proc, flt, cnt, retries>>

\* --- every strategy ---

\* save! at the end of perform. Today: UPDATE ... WHERE id = ?, whoever has
\* the row now. The candidate adds: AND locked_by_id is still mine.
Finish(p) ==
  /\ alive[p] /\ pc[p] = "performing"
  /\ pc' = [pc EXCEPT ![p] = "saved"]
  /\ \E retry \in BOOLEAN :
       /\ retry => retries < MaxRetries
       /\ IF Design = "candidate" /\ Mutant # "unfenced" /\ lockedBy # p
            THEN UNCHANGED <<job, retries>> /\ EndRun(p, FALSE)
            ELSE /\ EndRun(p, TRUE)
                 /\ lockedBy' = None
                 /\ finished' = ~retry
                 /\ performedAt' = IF retry THEN FALSE ELSE performedAt
                 /\ retries' = IF retry THEN retries + 1 ELSE retries
  /\ UNCHANGED <<advJob, alive, proc, flt, cnt>>

Unlock(p) ==
  /\ alive[p] /\ pc[p] = "saved"
  /\ advJob' = IF advJob = p THEN None ELSE advJob
  /\ pc' = [pc EXCEPT ![p] = "idle"]
  /\ flt' = [flt EXCEPT ![p] = ~Healthy(p)]
  /\ UNCHANGED <<ex, job, alive, proc, cnt, retries>>

\* --- processes, and what goes wrong with them ---

\* SIGKILL: the sessions close, so every advisory lock goes; the rows stay.
Crash(p) ==
  /\ alive[p] /\ crashes < MaxCrashes
  /\ alive' = [alive EXCEPT ![p] = FALSE]
  /\ session' = [session EXCEPT ![p] = FALSE]
  /\ advJob' = IF advJob = p THEN None ELSE advJob
  /\ crashes' = crashes + 1
  /\ UNCHANGED <<ex, job, pc, rec, fresh, flt, faults, halted, retries>>

\* SIGTERM, and the job does not finish within shutdown_timeout: the scheduler
\* kills the job's thread and the process exits. Today the killed thread's
\* cleanup (release_lock_claim, and destroying the process record) runs in a
\* transaction, and Active Record rolls back a transaction in a thread that
\* is being killed. So nothing is released, as after a SIGKILL. The candidate
\* releases the process's claims and deletes its record before it exits, which
\* is possible when the database can be reached and the process is not killed
\* from outside.
Stop(p) ==
  /\ alive[p] /\ pc[p] \in {"claimed", "performing"}
  /\ Cardinality({q \in Procs : halted[q]}) < MaxStops
  /\ alive' = [alive EXCEPT ![p] = FALSE]
  /\ session' = [session EXCEPT ![p] = FALSE]
  /\ advJob' = IF advJob = p THEN None ELSE advJob
  /\ halted' = [halted EXCEPT ![p] = TRUE]
  /\ IF Design = "candidate" /\ Mutant # "stop_without_release"
       THEN /\ lockedBy' = IF lockedBy = p THEN None ELSE lockedBy
            /\ rec' = [rec EXCEPT ![p] = "none"]
       ELSE UNCHANGED <<lockedBy, rec>>
  /\ UNCHANGED <<ex, finished, performedAt, pc, fresh, flt, crashes, faults, retries>>

\* EXPIRED_INTERVAL passes without a refresh: always for a dead process, and
\* as a fault for a live one that stalls or cannot reach the database.
Lapse(p) ==
  /\ rec[p] = "heartbeat" /\ fresh[p]
  /\ ~alive[p] \/ (LeaseCanLapse /\ faults < MaxFaults)
  /\ fresh' = [fresh EXCEPT ![p] = FALSE]
  /\ flt' = [flt EXCEPT ![p] = flt[p] \/ alive[p]]
  /\ faults' = IF alive[p] THEN faults + 1 ELSE faults
  /\ UNCHANGED <<ex, job, advJob, alive, pc, rec, session, crashes, halted, retries>>

\* Process#refresh, which also puts back a row that cleanup deleted.
Refresh(p) ==
  /\ alive[p] /\ ~AdvisoryHeartbeat
  /\ rec[p] = "none" \/ ~fresh[p]
  /\ rec' = [rec EXCEPT ![p] = "heartbeat"]
  /\ fresh' = [fresh EXCEPT ![p] = TRUE]
  /\ flt' = [flt EXCEPT ![p] = flt[p] /\ pc[p] # "idle"]
  /\ UNCHANGED <<ex, job, advJob, alive, pc, session, cnt, retries>>

\* The LISTEN connection dies; Postgres drops its advisory locks at once.
\* The job threads use other connections and go on.
Drop(p) ==
  /\ SessionCanDrop /\ faults < MaxFaults /\ alive[p] /\ session[p]
  /\ session' = [session EXCEPT ![p] = FALSE]
  /\ flt' = [flt EXCEPT ![p] = TRUE]
  /\ faults' = faults + 1
  /\ UNCHANGED <<ex, job, advJob, alive, pc, rec, fresh, crashes, halted, retries>>

\* The notifier reconnects and registers again.
Reregister(p) ==
  /\ alive[p] /\ AdvisoryHeartbeat /\ ~session[p]
  /\ session' = [session EXCEPT ![p] = TRUE]
  /\ rec' = [rec EXCEPT ![p] = "advisory"]
  /\ flt' = [flt EXCEPT ![p] = flt[p] /\ pc[p] # "idle"]
  /\ UNCHANGED <<ex, job, advJob, alive, pc, fresh, cnt, retries>>

\* A worker thread's connection dies mid-job and Postgres drops the advisory
\* lock on the job. Active Record reconnects on the next query; the thread
\* does not notice. A database restart is this and Drop, for every process.
JobDrop(p) ==
  /\ JobSessionCanDrop /\ faults < MaxFaults /\ alive[p] /\ pc[p] # "idle"
  /\ advJob' = IF advJob = p THEN None ELSE advJob
  /\ flt' = [flt EXCEPT ![p] = TRUE]
  /\ faults' = faults + 1
  /\ UNCHANGED <<ex, job, alive, pc, rec, session, fresh, crashes, halted, retries>>

\* Process.cleanup, run by q: Job.release_process, then delete the row.
Cleanup(q, p) ==
  /\ Mutant # "no_cleanup"
  /\ alive[q] /\ q # p /\ Inactive(p)
  /\ lockedBy' = IF lockedBy = p THEN None ELSE lockedBy
  /\ rec' = [rec EXCEPT ![p] = "none"]
  /\ UNCHANGED <<ex, finished, performedAt, advJob, alive, pc, session, fresh, flt, cnt, retries>>

Work(p) == \/ AdvisoryPeek(p) \/ AdvisoryClaim(p) \/ AdvisoryStart(p)
           \/ RowClaim(p) \/ RowStart(p) \/ Finish(p) \/ Unlock(p)

Next == \E p \in Procs : \/ Work(p) \/ Refresh(p) \/ Reregister(p)
                         \/ Crash(p) \/ Stop(p) \/ Lapse(p) \/ Drop(p) \/ JobDrop(p)
                         \/ \E q \in Procs : Cleanup(q, p)

Spec == Init /\ [][Next]_vars

\* Live processes keep working and keep their heartbeat up, time passes for
\* dead ones, cleanup keeps running. Crashes and faults are not fair: they stop.
FairSpec == /\ Spec
            /\ \A p \in Procs : /\ WF_vars(Work(p))
                                /\ WF_vars(~alive[p] /\ Lapse(p))
                                /\ WF_vars(\E q \in Procs : Cleanup(q, p))
                                /\ WF_vars(Refresh(p)) /\ WF_vars(Reregister(p))

\* --- the promises, in this design's terms ---

Ideal == INSTANCE JobIdeal WITH
  requeues   <- retries,
  owner      <- lockedBy,
  performing <- {p \in Procs : alive[p] /\ pc[p] = "performing"},
  faulted    <- {p \in Procs : flt[p]},
  started    <- 1..runNo,
  completed  <- done,
  recorded   <- recRunning \cup recInterrupted \cup recCompleted,
  recordedCompleted <- recCompleted

OnePerformer       == Ideal!OnePerformer
OwnerNamed         == Ideal!OwnerNamed
Fenced             == Ideal!Fenced
FinishedIsFinal    == Ideal!FinishedIsFinal
RunsRecorded       == Ideal!RunsRecorded
CompletionsRecorded == Ideal!CompletionsRecorded
EventuallyFinished == Ideal!EventuallyFinished

\* --- not a promise: something a design can do where it is possible ---

\* A process that stopped has released its job. IDEAL.md promises only that
\* the job is released in the end, because a release at shutdown cannot always
\* happen. Today's design never does it; the candidate does.
StoppedOwnsNothing == \A p \in Procs : halted[p] => lockedBy # p

\* --- states that must be reachable, each stated as its denial ---

NeverFinished      == ~finished
NeverRetried       == retries = 0
NeverTwoPerformers == Cardinality({p \in Procs : alive[p] /\ pc[p] = "performing"}) <= 1
NeverTwoCompletions == Cardinality(done) <= 1 + retries
NeverStopped == \A p \in Procs : ~halted[p]
NeverReleased      == [][lockedBy' = None => \E p \in Procs : pc[p] = "performing" /\ pc'[p] = "saved"]_vars
=============================================================================
