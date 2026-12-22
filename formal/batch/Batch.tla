-------------------------------- MODULE Batch --------------------------------
(* A specification of how we expect GoodJob to work: one batch whose jobs
   finish or are discarded in several threads. Each thread then makes its
   pass over the batch (BatchRecord#_continue_discard_or_finish), the callback
   jobs are enqueued and performed, and cleanup deletes a finished batch. The
   batch can also be enqueued again, retried, filled by Batch.enqueue_all, and
   changed from the dashboard. Written in PlusCal. README.md maps each step to
   its Ruby method. Its invariants and properties are at the top of the
   algorithm, in the define block. *)
EXTENDS Naturals, FiniteSets

CONSTANTS
  Jobs,         \* jobs that are in the batch at the start
  LateJobs,     \* jobs that are added to the batch with `add` while it runs
  MovedJobs,    \* late jobs that were already running, in another batch, when they were added
  EnqueuedJobs, \* jobs that the next call to enqueue adds, one at a time
  Rejectable,   \* a concurrency limit may refuse a job that enqueue adds
  Filling,      \* the batch starts out not enqueued yet, still being filled
  EnqueueAll,   \* the batch is created by Batch.enqueue_all
  MaxOpens,     \* how many times the batch may be enqueued
  Retries,      \* how many times Batch#retry may be called
  RetryJob,     \* one discarded job may be retried with Job#retry_job
  Dashboard,    \* a job may be discarded from the dashboard
  Stale,        \* whoever enqueues or retries the batch may hold an instance that was not reloaded
  OnDiscard, OnSuccess, OnFinish,  \* which callbacks the batch has
  Deferred,     \* the callback job classes enqueue after the transaction commits
  MaxKills,     \* how many times a process may be killed between two of its steps
  Mutant        \* "none", or a deliberate break that some property must catch

Events  == {"discard", "success", "finish"}
AllJobs == Jobs \cup LateJobs \cup EnqueuedJobs
Tasks   == AllJobs \cup Events  \* each job, and each callback job, owes the batch one pass
Sweeper == "sweeper"

(* --algorithm Batch

variables
  \* each job: "absent" (not added yet), "queued", "succeeded" or "discarded"
  job = [j \in AllJobs |-> IF j \in Jobs THEN "queued" ELSE "absent"],
  late = {},                               \* the jobs added after jobs_finished_at was set
  \* good_job_batches columns. Batch.enqueue_all inserts the row with enqueued_at.
  enqueuedAt = IF EnqueueAll THEN Mutant = "enqueue_all_marks_early" ELSE ~Filling,
  discardedAt = FALSE, jobsFinishedAt = FALSE, finishedAt = FALSE,
  exists = TRUE,                           \* the batch's row
  opens = IF Filling THEN 0 ELSE 1,        \* how many times the batch was enqueued
  filling = Filling,                       \* a call to enqueue, or a retry, has not finished
  \* each callback job: "none", "pending" (deferred, not inserted yet), "queued" or "done"
  cb = [e \in Events |-> "none"],
  \* what an observer can tell, for the properties: how often each callback
  \* was enqueued since the batch was opened, and whether a job of the batch
  \* was discarded since then
  enq = [e \in Events |-> 0],
  openDiscard = FALSE,
  retried = 0,
  \* the columns as the in-memory instance of whoever enqueues or retries the
  \* batch last saw them
  mem = [discardedAt |-> FALSE, jobsFinishedAt |-> FALSE, finishedAt |-> FALSE],
  due = [t \in Tasks |-> FALSE],           \* the passes that are still to be made
  missing = FALSE,                         \* a callback job ran after its batch was deleted
  kills = 0;

define
  \* ==========================================================================
  \* INVARIANTS AND PROPERTIES. They state the properties in README.md, "batch".
  \* Each must hold in every order of the steps below, in every model.
  \* ==========================================================================

  \* A job that is added after the batch said its jobs had finished changes
  \* nothing, so the properties are about the other jobs.
  Members      == AllJobs \ late
  JobsDone     == \A j \in Members : job[j] # "queued"
  \* The callback jobs that are owed or enqueued, and have not completed.
  Outstanding  == {e \in Events : cb[e] \in {"pending", "queued"}}

  \* Each callback is enqueued at most once for each time the batch is opened.
  CallbackOnce == \A e \in Events : enq[e] <= 1

  \* A batch that is being filled runs no callbacks for that opening: before
  \* its first enqueue, and while a call to enqueue or retry has not finished.
  NoCallbacksWhileFilling == filling => \A e \in Events : enq[e] = 0

  \* The batch says its jobs have finished only when they all have. on_success
  \* and on_finish are enqueued only once it says so, and it is finished only after.
  JobsFinishedRecorded ==
    /\ jobsFinishedAt => JobsDone
    /\ enq["success"] > 0 \/ enq["finish"] > 0 => jobsFinishedAt
    /\ finishedAt => jobsFinishedAt

  \* on_success and on_finish wait for every job.
  CallbacksAfterJobs == enq["success"] > 0 \/ enq["finish"] > 0 => JobsDone

  \* on_success means that no job was discarded since the batch was opened.
  SuccessMeansNoneDiscarded == enq["success"] > 0 => ~openDiscard

  \* on_discard means that a job was discarded since the batch was opened.
  DiscardCallbackMeansDiscard == enq["discard"] > 0 => openDiscard

  \* A batch is finished only once its callback jobs have completed.
  FinishedAfterCallbacks == finishedAt => Outstanding = {}

  \* A callback job finds its batch.
  CallbackFindsBatch == ~missing

  \* The batch says its jobs have finished in the end, and stays so.
  EventuallyJobsFinished == <>[]jobsFinishedAt

  \* The callbacks that are due are enqueued in the end.
  EventuallyCallbacks ==
    <>[](/\ JobsDone
         /\ OnFinish => enq["finish"] >= 1
         /\ OnDiscard /\ openDiscard => enq["discard"] >= 1
         /\ OnSuccess /\ ~openDiscard => enq["success"] >= 1)

  \* A batch whose jobs all finish is finished in the end.
  EventuallyFinished == <>[]finishedAt

  \* The type invariant: every variable holds the kind of value that it should.
  \* This is not from README.md. It is the customary first check of a TLA+
  \* specification, and it catches mistakes in the specification itself.
  TypeOK ==
    /\ job \in [AllJobs -> {"absent", "queued", "succeeded", "discarded"}]
    /\ late \subseteq LateJobs
    /\ enqueuedAt \in BOOLEAN /\ discardedAt \in BOOLEAN
    /\ jobsFinishedAt \in BOOLEAN /\ finishedAt \in BOOLEAN /\ exists \in BOOLEAN
    /\ opens \in 0..MaxOpens /\ filling \in BOOLEAN /\ retried \in 0..Retries
    /\ cb \in [Events -> {"none", "pending", "queued", "done"}]
    /\ enq \in [Events -> Nat] /\ openDiscard \in BOOLEAN
    /\ mem \in [{"discardedAt", "jobsFinishedAt", "finishedAt"} -> BOOLEAN]
    /\ due \in [Tasks -> BOOLEAN]
    /\ missing \in BOOLEAN /\ kills \in 0..MaxKills

  \* ==========================================================================
  \* Helpers for the steps below. A transaction reads the batch as a record,
  \* Cur, and the step writes back what it decides, with the apply macro.
  \* ==========================================================================

  Cur == [job |-> job, enqueuedAt |-> enqueuedAt, discardedAt |-> discardedAt,
          jobsFinishedAt |-> jobsFinishedAt, finishedAt |-> finishedAt,
          cb |-> cb, enq |-> enq]

  Columns(st) == [discardedAt |-> st.discardedAt, jobsFinishedAt |-> st.jobsFinishedAt,
                  finishedAt |-> st.finishedAt]

  WithNew(callbacks, new) ==
    [e \in Events |-> IF e \in new THEN IF Deferred THEN "pending" ELSE "queued"
                                   ELSE callbacks[e]]

  Enqueued(st, new) ==
    [st EXCEPT !.cb = WithNew(st.cb, new),
               !.enq = [e \in Events |-> IF e \in new THEN st.enq[e] + 1 ELSE st.enq[e]]]

  \* A job is saved as finished or discarded, in one transaction. A discard is
  \* recorded on the batch in that transaction, and on_discard is enqueued in
  \* it if the batch is enqueued. A job that was added after the batch's jobs
  \* had finished changes nothing.
  Save(t, outcome, st) ==
    LET isDiscard == outcome = "discarded" \/ Mutant = "discard_unprompted"
        counts    == t \notin late \/ Mutant = "count_late_jobs"
        marks     == /\ isDiscard /\ counts /\ ~st.discardedAt
                     /\ Mutant # "discard_in_pass"
        callNow   == /\ marks /\ OnDiscard /\ Mutant # "no_discard_callback"
                     /\ st.enqueuedAt \/ Mutant = "callbacks_while_filling"
        saved     == [st EXCEPT !.job = [st.job EXCEPT ![t] = outcome],
                                !.discardedAt = st.discardedAt \/ marks]
    IN Enqueued(saved, IF callNow THEN {"discard"} ELSE {})

  AllDone(jobs) ==
    IF Mutant = "callbacks_before_jobs" THEN \E j \in AllJobs : jobs[j] \notin {"queued", "absent"}
                                        ELSE \A j \in AllJobs : jobs[j] # "queued"

  \* One pass of _continue_discard_or_finish, on behalf of task t. It is one
  \* transaction under the batch's advisory lock. A pass that ends a call to
  \* enqueue (final) also enqueues on_discard for a discard that happened
  \* while the batch was being filled. The pass itself never looks for
  \* discards in the mutants discard_in_pass and read_all_jobs, which are how
  \* today's code and an earlier proposal do it.
  PassOn(t, st, final) ==
    LET isE     == st.enqueuedAt \/ Mutant = "callbacks_while_filling"
        found   == \/ Mutant = "discard_in_pass" /\ t \in AllJobs /\ st.job[t] = "discarded"
                   \/ Mutant = "read_all_jobs" /\ \E j \in AllJobs \ late : st.job[j] = "discarded"
        newDisc == found /\ ~st.discardedAt /\ isE
        disc    == st.discardedAt \/ newDisc
        setJD   == /\ Mutant # "no_jobs_finished" /\ isE /\ AllDone(st.job)
                   /\ ~st.jobsFinishedAt \/ Mutant = "enqueue_again"
        new     == (IF (newDisc \/ (final /\ st.discardedAt)) /\ OnDiscard /\ Mutant # "no_discard_callback"
                    THEN {"discard"} ELSE {})
                   \cup (IF setJD /\ ~disc /\ OnSuccess THEN {"success"} ELSE {})
                   \cup (IF setJD /\ OnFinish THEN {"finish"} ELSE {})
        jd      == st.jobsFinishedAt \/ setJD
        after   == Enqueued([st EXCEPT !.discardedAt = disc, !.jobsFinishedAt = jd], new)
        unfinished == \E e \in Events : after.cb[e] \in {"queued", "pending"}
        fin     == /\ Mutant # "never_finish" /\ jd
                   /\ ~unfinished \/ Mutant = "finish_early"
    IN [after EXCEPT !.finishedAt = st.finishedAt \/ fin]

  \* Batch#enqueue on a batch that was enqueued before: the first transaction.
  \* It writes every column, whatever the in-memory instance holds.
  ReopenReset(st) ==
    [st EXCEPT !.enqueuedAt = st.enqueuedAt /\ Mutant = "keep_enqueued_at",
               !.discardedAt = IF Mutant = "stale_enqueue" /\ ~mem.discardedAt
                               THEN st.discardedAt ELSE FALSE,
               !.jobsFinishedAt = FALSE, !.finishedAt = FALSE,
               !.enq = [e \in Events |-> 0]]

  \* Batch#enqueue on a batch that is still being filled, and was saved by
  \* `add`: the same transaction. It keeps a discard from the filling.
  FirstReset(st) ==
    [st EXCEPT !.discardedAt = st.discardedAt /\ Mutant # "reset_clears_filling_discard"]

  \* Batch#retry: the reset, which writes every column, whatever the
  \* in-memory instance holds.
  RetryReset(st) ==
    LET keep(c) == Mutant = "stale_retry" /\ ~mem[c]
    IN [st EXCEPT !.discardedAt = keep("discardedAt") /\ st.discardedAt,
                  !.jobsFinishedAt = keep("jobsFinishedAt") /\ st.jobsFinishedAt,
                  !.finishedAt = keep("finishedAt") /\ st.finishedAt,
                  !.enq = [e \in Events |-> 0]]

  \* The batch's discarded jobs are retried.
  Retried(st) ==
    [st EXCEPT !.job = [j \in AllJobs |-> IF st.job[j] = "discarded" THEN "queued" ELSE st.job[j]]]

  \* The batch is gone, or nothing is left to do for it, so no sweeper is
  \* needed. A sweeper runs only in models with kills: without a fault, every
  \* pass that is needed is made by whoever changed the batch.
  Sweeps == MaxKills > 0
end define;

\* A transaction writes back the record that it decided on.
macro apply(st) begin
  job := st.job;
  enqueuedAt := st.enqueuedAt;
  discardedAt := st.discardedAt;
  jobsFinishedAt := st.jobsFinishedAt;
  finishedAt := st.finishedAt;
  cb := st.cb;
  enq := st.enq;
end macro;

\* A job of the batch, and the worker that performs it.
fair process member \in AllJobs
variable elsewhere = FALSE;
begin
Join:
  \* Batch#add: a late job joins the batch while it runs. Nothing else is
  \* touched. A moved job was already running in another batch, and its
  \* worker may have loaded it before or after it was moved.
  if self \in LateJobs then
    await job[self] = "absent" /\ exists;
    job[self] := "queued";
    late := IF jobsFinishedAt THEN late \cup {self} ELSE late;
    if self \in MovedJobs then
      with before \in BOOLEAN do
        elsewhere := before;
      end with;
    end if;
  end if;
Perform:
  await job[self] = "queued";
  either
    \* The end of Job#perform: the job is saved as finished or discarded.
    with outcome \in {"succeeded", "discarded"} do
      apply(Save(self, outcome, Cur));
      openDiscard := openDiscard \/ (outcome = "discarded" /\ self \notin late);
    end with;
    due[self] := TRUE;
  or
    \* Job#discard_job, from the dashboard, on a job that is not running.
    await Dashboard;
    if Mutant = "dashboard_skips_batch" then
      job[self] := "discarded";
    else
      apply(Save(self, "discarded", Cur));
      due[self] := TRUE;
    end if;
    openDiscard := openDiscard \/ self \notin late;
  end either;
Pass:
  \* The perform_unlocked callback: the worker's pass over the batch that the
  \* job is in now.
  await due[self];
  due[self] := FALSE;
  if exists /\ ~(Mutant = "pass_old_batch" /\ elsewhere) then
    apply(PassOn(self, Cur, FALSE));
  end if;
  \* A retried job is performed again.
  goto Perform;
end process;

\* A callback job. It can be enqueued again after the batch is opened again.
fair process callback \in Events
begin
Callback:
  while TRUE do
    either
      \* after_all_transactions_commit: a deferred callback job is inserted.
      await cb[self] = "pending";
      cb[self] := "queued";
    or
      \* A worker performs the callback job, which deserializes its batch.
      await cb[self] = "queued";
      cb[self] := "done";
      due[self] := TRUE;
      missing := missing \/ ~exists;
    or
      \* That worker's pass over the batch.
      await due[self];
      due[self] := FALSE;
      if exists then
        apply(PassOn(self, Cur, FALSE));
      end if;
    end either;
  end while;
end process;

\* Whoever calls Batch#enqueue, or Batch.enqueue_all.
fair process enqueuer = "enqueuer"
variable toAdd = EnqueuedJobs;
begin
Enqueue:
  while TRUE do
    await exists /\ opens < MaxOpens /\ (opens = 0 \/ ~filling);
    if opens > 0 then
      \* A batch that was enqueued before. A first transaction clears
      \* enqueued_at, discarded_at, jobs_finished_at and finished_at.
      apply(ReopenReset(Cur));
      filling := TRUE;
      late := {};
      openDiscard := FALSE;
      \* The instance now holds nil for every column that it set, even one
      \* that the update skipped.
      mem := [discardedAt |-> FALSE, jobsFinishedAt |-> FALSE, finishedAt |-> FALSE];
    elsif ~EnqueueAll then
      \* A batch that is still being filled was saved by `add`, so it gets
      \* the same first transaction.
      apply(FirstReset(Cur));
    end if;
AddJobs:
    \* add, or Batch.enqueue_all for concurrency-limited jobs: the jobs are
    \* enqueued one at a time. A concurrency limit may refuse one.
    while toAdd # {} do
      with j \in toAdd do
        either
          job[j] := "queued";
        or
          await Rejectable;
        end either;
        toAdd := toAdd \ {j};
      end with;
    end while;
Final:
    \* A second transaction sets enqueued_at and makes a pass.
    opens := opens + 1;
    filling := FALSE;
    if EnqueueAll /\ Mutant = "enqueue_all_no_pass" then
      enqueuedAt := TRUE;
    else
      apply(PassOn(Sweeper, [Cur EXCEPT !.enqueuedAt = TRUE], TRUE));
      mem := IF Stale THEN Columns(PassOn(Sweeper, [Cur EXCEPT !.enqueuedAt = TRUE], TRUE)) ELSE mem;
    end if;
  end while;
end process;

\* Whoever calls Batch#retry on a batch with a discarded job.
fair process retrier = "retrier"
begin
Retry:
  await /\ retried < Retries /\ exists /\ ~filling
        /\ \E j \in AllJobs : job[j] = "discarded";
  retried := retried + 1;
  late := {};
  openDiscard := FALSE;
  if Mutant = "retry_after_commit" then
    \* The reset commits, and the jobs are retried after the commit.
    apply(RetryReset(Cur));
    filling := TRUE;
RetryJobs:
    apply(PassOn(Sweeper, Retried(Cur), FALSE));
    filling := FALSE;
  else
    \* One transaction resets the batch, retries its discarded jobs, and
    \* makes a pass.
    apply(PassOn(Sweeper, Retried(RetryReset(Cur)), FALSE));
    mem := IF Stale THEN Columns(PassOn(Sweeper, Retried(RetryReset(Cur)), FALSE)) ELSE mem;
  end if;
RetryDone:
  skip;
end process;

\* Whoever calls Job#retry_job on one discarded job of the batch, as the
\* dashboard does. If the batch's jobs had finished, the same transaction
\* opens the batch again, as Batch#retry does.
fair process jobRetrier = "jobRetrier"
begin
RetryOne:
  await RetryJob /\ exists /\ ~filling /\ \E j \in AllJobs : job[j] = "discarded";
  with j \in {k \in AllJobs : job[k] = "discarded"} do
    if jobsFinishedAt /\ Mutant # "retry_job_no_reopen" then
      apply([RetryReset(Cur) EXCEPT !.job = [job EXCEPT ![j] = "queued"]]);
      late := {};
      openDiscard := FALSE;
    else
      job[j] := "queued";
    end if;
  end with;
end process;

\* Whoever holds the batch instance may reload it.
process holder = "holder"
begin
Reload:
  while TRUE do
    await Stale;
    mem := Columns(Cur);
  end while;
end process;

\* After a fault, something keeps making a pass over unfinished batches, so
\* that a pass that was lost with its process is made up for.
fair process sweeper = Sweeper
begin
Sweep:
  while TRUE do
    await Sweeps /\ exists /\ ~finishedAt;
    apply(PassOn(Sweeper, Cur, FALSE));
  end while;
end process;

\* GoodJob.cleanup_preserved_jobs deletes a finished batch.
process cleanup = "cleanup"
begin
Clean:
  await exists /\ finishedAt;
  exists := FALSE;
end process;

\* A process is killed after it saved a job, and before its pass. Not fair: it
\* happens, and then stops. A process that is killed after a commit and before
\* the insert that follows loses nothing, because the callback job is on record.
process trouble = "trouble"
begin
Trouble:
  while TRUE do
    await kills < MaxKills;
    with t \in Tasks do
      await due[t];
      due[t] := FALSE;
    end with;
    kills := kills + 1;
  end while;
end process;

end algorithm; *)
\* BEGIN TRANSLATION (chksum(pcal) = "b5a5fd92" /\ chksum(tla) = "34b55869")
VARIABLES job, late, enqueuedAt, discardedAt, jobsFinishedAt, finishedAt, 
          exists, opens, filling, cb, enq, openDiscard, retried, mem, due, 
          missing, kills, pc

(* define statement *)
Members      == AllJobs \ late
JobsDone     == \A j \in Members : job[j] # "queued"

Outstanding  == {e \in Events : cb[e] \in {"pending", "queued"}}


CallbackOnce == \A e \in Events : enq[e] <= 1



NoCallbacksWhileFilling == filling => \A e \in Events : enq[e] = 0



JobsFinishedRecorded ==
  /\ jobsFinishedAt => JobsDone
  /\ enq["success"] > 0 \/ enq["finish"] > 0 => jobsFinishedAt
  /\ finishedAt => jobsFinishedAt


CallbacksAfterJobs == enq["success"] > 0 \/ enq["finish"] > 0 => JobsDone


SuccessMeansNoneDiscarded == enq["success"] > 0 => ~openDiscard


DiscardCallbackMeansDiscard == enq["discard"] > 0 => openDiscard


FinishedAfterCallbacks == finishedAt => Outstanding = {}


CallbackFindsBatch == ~missing


EventuallyJobsFinished == <>[]jobsFinishedAt


EventuallyCallbacks ==
  <>[](/\ JobsDone
       /\ OnFinish => enq["finish"] >= 1
       /\ OnDiscard /\ openDiscard => enq["discard"] >= 1
       /\ OnSuccess /\ ~openDiscard => enq["success"] >= 1)


EventuallyFinished == <>[]finishedAt




TypeOK ==
  /\ job \in [AllJobs -> {"absent", "queued", "succeeded", "discarded"}]
  /\ late \subseteq LateJobs
  /\ enqueuedAt \in BOOLEAN /\ discardedAt \in BOOLEAN
  /\ jobsFinishedAt \in BOOLEAN /\ finishedAt \in BOOLEAN /\ exists \in BOOLEAN
  /\ opens \in 0..MaxOpens /\ filling \in BOOLEAN /\ retried \in 0..Retries
  /\ cb \in [Events -> {"none", "pending", "queued", "done"}]
  /\ enq \in [Events -> Nat] /\ openDiscard \in BOOLEAN
  /\ mem \in [{"discardedAt", "jobsFinishedAt", "finishedAt"} -> BOOLEAN]
  /\ due \in [Tasks -> BOOLEAN]
  /\ missing \in BOOLEAN /\ kills \in 0..MaxKills






Cur == [job |-> job, enqueuedAt |-> enqueuedAt, discardedAt |-> discardedAt,
        jobsFinishedAt |-> jobsFinishedAt, finishedAt |-> finishedAt,
        cb |-> cb, enq |-> enq]

Columns(st) == [discardedAt |-> st.discardedAt, jobsFinishedAt |-> st.jobsFinishedAt,
                finishedAt |-> st.finishedAt]

WithNew(callbacks, new) ==
  [e \in Events |-> IF e \in new THEN IF Deferred THEN "pending" ELSE "queued"
                                 ELSE callbacks[e]]

Enqueued(st, new) ==
  [st EXCEPT !.cb = WithNew(st.cb, new),
             !.enq = [e \in Events |-> IF e \in new THEN st.enq[e] + 1 ELSE st.enq[e]]]





Save(t, outcome, st) ==
  LET isDiscard == outcome = "discarded" \/ Mutant = "discard_unprompted"
      counts    == t \notin late \/ Mutant = "count_late_jobs"
      marks     == /\ isDiscard /\ counts /\ ~st.discardedAt
                   /\ Mutant # "discard_in_pass"
      callNow   == /\ marks /\ OnDiscard /\ Mutant # "no_discard_callback"
                   /\ st.enqueuedAt \/ Mutant = "callbacks_while_filling"
      saved     == [st EXCEPT !.job = [st.job EXCEPT ![t] = outcome],
                              !.discardedAt = st.discardedAt \/ marks]
  IN Enqueued(saved, IF callNow THEN {"discard"} ELSE {})

AllDone(jobs) ==
  IF Mutant = "callbacks_before_jobs" THEN \E j \in AllJobs : jobs[j] \notin {"queued", "absent"}
                                      ELSE \A j \in AllJobs : jobs[j] # "queued"







PassOn(t, st, final) ==
  LET isE     == st.enqueuedAt \/ Mutant = "callbacks_while_filling"
      found   == \/ Mutant = "discard_in_pass" /\ t \in AllJobs /\ st.job[t] = "discarded"
                 \/ Mutant = "read_all_jobs" /\ \E j \in AllJobs \ late : st.job[j] = "discarded"
      newDisc == found /\ ~st.discardedAt /\ isE
      disc    == st.discardedAt \/ newDisc
      setJD   == /\ Mutant # "no_jobs_finished" /\ isE /\ AllDone(st.job)
                 /\ ~st.jobsFinishedAt \/ Mutant = "enqueue_again"
      new     == (IF (newDisc \/ (final /\ st.discardedAt)) /\ OnDiscard /\ Mutant # "no_discard_callback"
                  THEN {"discard"} ELSE {})
                 \cup (IF setJD /\ ~disc /\ OnSuccess THEN {"success"} ELSE {})
                 \cup (IF setJD /\ OnFinish THEN {"finish"} ELSE {})
      jd      == st.jobsFinishedAt \/ setJD
      after   == Enqueued([st EXCEPT !.discardedAt = disc, !.jobsFinishedAt = jd], new)
      unfinished == \E e \in Events : after.cb[e] \in {"queued", "pending"}
      fin     == /\ Mutant # "never_finish" /\ jd
                 /\ ~unfinished \/ Mutant = "finish_early"
  IN [after EXCEPT !.finishedAt = st.finishedAt \/ fin]



ReopenReset(st) ==
  [st EXCEPT !.enqueuedAt = st.enqueuedAt /\ Mutant = "keep_enqueued_at",
             !.discardedAt = IF Mutant = "stale_enqueue" /\ ~mem.discardedAt
                             THEN st.discardedAt ELSE FALSE,
             !.jobsFinishedAt = FALSE, !.finishedAt = FALSE,
             !.enq = [e \in Events |-> 0]]



FirstReset(st) ==
  [st EXCEPT !.discardedAt = st.discardedAt /\ Mutant # "reset_clears_filling_discard"]



RetryReset(st) ==
  LET keep(c) == Mutant = "stale_retry" /\ ~mem[c]
  IN [st EXCEPT !.discardedAt = keep("discardedAt") /\ st.discardedAt,
                !.jobsFinishedAt = keep("jobsFinishedAt") /\ st.jobsFinishedAt,
                !.finishedAt = keep("finishedAt") /\ st.finishedAt,
                !.enq = [e \in Events |-> 0]]


Retried(st) ==
  [st EXCEPT !.job = [j \in AllJobs |-> IF st.job[j] = "discarded" THEN "queued" ELSE st.job[j]]]




Sweeps == MaxKills > 0

VARIABLES elsewhere, toAdd

vars == << job, late, enqueuedAt, discardedAt, jobsFinishedAt, finishedAt, 
           exists, opens, filling, cb, enq, openDiscard, retried, mem, due, 
           missing, kills, pc, elsewhere, toAdd >>

ProcSet == (AllJobs) \cup (Events) \cup {"enqueuer"} \cup {"retrier"} \cup {"jobRetrier"} \cup {"holder"} \cup {Sweeper} \cup {"cleanup"} \cup {"trouble"}

Init == (* Global variables *)
        /\ job = [j \in AllJobs |-> IF j \in Jobs THEN "queued" ELSE "absent"]
        /\ late = {}
        /\ enqueuedAt = (IF EnqueueAll THEN Mutant = "enqueue_all_marks_early" ELSE ~Filling)
        /\ discardedAt = FALSE
        /\ jobsFinishedAt = FALSE
        /\ finishedAt = FALSE
        /\ exists = TRUE
        /\ opens = IF Filling THEN 0 ELSE 1
        /\ filling = Filling
        /\ cb = [e \in Events |-> "none"]
        /\ enq = [e \in Events |-> 0]
        /\ openDiscard = FALSE
        /\ retried = 0
        /\ mem = [discardedAt |-> FALSE, jobsFinishedAt |-> FALSE, finishedAt |-> FALSE]
        /\ due = [t \in Tasks |-> FALSE]
        /\ missing = FALSE
        /\ kills = 0
        (* Process member *)
        /\ elsewhere = [self \in AllJobs |-> FALSE]
        (* Process enqueuer *)
        /\ toAdd = EnqueuedJobs
        /\ pc = [self \in ProcSet |-> CASE self \in AllJobs -> "Join"
                                        [] self \in Events -> "Callback"
                                        [] self = "enqueuer" -> "Enqueue"
                                        [] self = "retrier" -> "Retry"
                                        [] self = "jobRetrier" -> "RetryOne"
                                        [] self = "holder" -> "Reload"
                                        [] self = Sweeper -> "Sweep"
                                        [] self = "cleanup" -> "Clean"
                                        [] self = "trouble" -> "Trouble"]

Join(self) == /\ pc[self] = "Join"
              /\ IF self \in LateJobs
                    THEN /\ job[self] = "absent" /\ exists
                         /\ job' = [job EXCEPT ![self] = "queued"]
                         /\ late' = (IF jobsFinishedAt THEN late \cup {self} ELSE late)
                         /\ IF self \in MovedJobs
                               THEN /\ \E before \in BOOLEAN:
                                         elsewhere' = [elsewhere EXCEPT ![self] = before]
                               ELSE /\ TRUE
                                    /\ UNCHANGED elsewhere
                    ELSE /\ TRUE
                         /\ UNCHANGED << job, late, elsewhere >>
              /\ pc' = [pc EXCEPT ![self] = "Perform"]
              /\ UNCHANGED << enqueuedAt, discardedAt, jobsFinishedAt, 
                              finishedAt, exists, opens, filling, cb, enq, 
                              openDiscard, retried, mem, due, missing, kills, 
                              toAdd >>

Perform(self) == /\ pc[self] = "Perform"
                 /\ job[self] = "queued"
                 /\ \/ /\ \E outcome \in {"succeeded", "discarded"}:
                            /\ job' = (Save(self, outcome, Cur)).job
                            /\ enqueuedAt' = (Save(self, outcome, Cur)).enqueuedAt
                            /\ discardedAt' = (Save(self, outcome, Cur)).discardedAt
                            /\ jobsFinishedAt' = (Save(self, outcome, Cur)).jobsFinishedAt
                            /\ finishedAt' = (Save(self, outcome, Cur)).finishedAt
                            /\ cb' = (Save(self, outcome, Cur)).cb
                            /\ enq' = (Save(self, outcome, Cur)).enq
                            /\ openDiscard' = (openDiscard \/ (outcome = "discarded" /\ self \notin late))
                       /\ due' = [due EXCEPT ![self] = TRUE]
                    \/ /\ Dashboard
                       /\ IF Mutant = "dashboard_skips_batch"
                             THEN /\ job' = [job EXCEPT ![self] = "discarded"]
                                  /\ UNCHANGED << enqueuedAt, discardedAt, 
                                                  jobsFinishedAt, finishedAt, 
                                                  cb, enq, due >>
                             ELSE /\ job' = (Save(self, "discarded", Cur)).job
                                  /\ enqueuedAt' = (Save(self, "discarded", Cur)).enqueuedAt
                                  /\ discardedAt' = (Save(self, "discarded", Cur)).discardedAt
                                  /\ jobsFinishedAt' = (Save(self, "discarded", Cur)).jobsFinishedAt
                                  /\ finishedAt' = (Save(self, "discarded", Cur)).finishedAt
                                  /\ cb' = (Save(self, "discarded", Cur)).cb
                                  /\ enq' = (Save(self, "discarded", Cur)).enq
                                  /\ due' = [due EXCEPT ![self] = TRUE]
                       /\ openDiscard' = (openDiscard \/ self \notin late)
                 /\ pc' = [pc EXCEPT ![self] = "Pass"]
                 /\ UNCHANGED << late, exists, opens, filling, retried, mem, 
                                 missing, kills, elsewhere, toAdd >>

Pass(self) == /\ pc[self] = "Pass"
              /\ due[self]
              /\ due' = [due EXCEPT ![self] = FALSE]
              /\ IF exists /\ ~(Mutant = "pass_old_batch" /\ elsewhere[self])
                    THEN /\ job' = (PassOn(self, Cur, FALSE)).job
                         /\ enqueuedAt' = (PassOn(self, Cur, FALSE)).enqueuedAt
                         /\ discardedAt' = (PassOn(self, Cur, FALSE)).discardedAt
                         /\ jobsFinishedAt' = (PassOn(self, Cur, FALSE)).jobsFinishedAt
                         /\ finishedAt' = (PassOn(self, Cur, FALSE)).finishedAt
                         /\ cb' = (PassOn(self, Cur, FALSE)).cb
                         /\ enq' = (PassOn(self, Cur, FALSE)).enq
                    ELSE /\ TRUE
                         /\ UNCHANGED << job, enqueuedAt, discardedAt, 
                                         jobsFinishedAt, finishedAt, cb, enq >>
              /\ pc' = [pc EXCEPT ![self] = "Perform"]
              /\ UNCHANGED << late, exists, opens, filling, openDiscard, 
                              retried, mem, missing, kills, elsewhere, toAdd >>

member(self) == Join(self) \/ Perform(self) \/ Pass(self)

Callback(self) == /\ pc[self] = "Callback"
                  /\ \/ /\ cb[self] = "pending"
                        /\ cb' = [cb EXCEPT ![self] = "queued"]
                        /\ UNCHANGED <<job, enqueuedAt, discardedAt, jobsFinishedAt, finishedAt, enq, due, missing>>
                     \/ /\ cb[self] = "queued"
                        /\ cb' = [cb EXCEPT ![self] = "done"]
                        /\ due' = [due EXCEPT ![self] = TRUE]
                        /\ missing' = (missing \/ ~exists)
                        /\ UNCHANGED <<job, enqueuedAt, discardedAt, jobsFinishedAt, finishedAt, enq>>
                     \/ /\ due[self]
                        /\ due' = [due EXCEPT ![self] = FALSE]
                        /\ IF exists
                              THEN /\ job' = (PassOn(self, Cur, FALSE)).job
                                   /\ enqueuedAt' = (PassOn(self, Cur, FALSE)).enqueuedAt
                                   /\ discardedAt' = (PassOn(self, Cur, FALSE)).discardedAt
                                   /\ jobsFinishedAt' = (PassOn(self, Cur, FALSE)).jobsFinishedAt
                                   /\ finishedAt' = (PassOn(self, Cur, FALSE)).finishedAt
                                   /\ cb' = (PassOn(self, Cur, FALSE)).cb
                                   /\ enq' = (PassOn(self, Cur, FALSE)).enq
                              ELSE /\ TRUE
                                   /\ UNCHANGED << job, enqueuedAt, 
                                                   discardedAt, jobsFinishedAt, 
                                                   finishedAt, cb, enq >>
                        /\ UNCHANGED missing
                  /\ pc' = [pc EXCEPT ![self] = "Callback"]
                  /\ UNCHANGED << late, exists, opens, filling, openDiscard, 
                                  retried, mem, kills, elsewhere, toAdd >>

callback(self) == Callback(self)

Enqueue == /\ pc["enqueuer"] = "Enqueue"
           /\ exists /\ opens < MaxOpens /\ (opens = 0 \/ ~filling)
           /\ IF opens > 0
                 THEN /\ job' = (ReopenReset(Cur)).job
                      /\ enqueuedAt' = (ReopenReset(Cur)).enqueuedAt
                      /\ discardedAt' = (ReopenReset(Cur)).discardedAt
                      /\ jobsFinishedAt' = (ReopenReset(Cur)).jobsFinishedAt
                      /\ finishedAt' = (ReopenReset(Cur)).finishedAt
                      /\ cb' = (ReopenReset(Cur)).cb
                      /\ enq' = (ReopenReset(Cur)).enq
                      /\ filling' = TRUE
                      /\ late' = {}
                      /\ openDiscard' = FALSE
                      /\ mem' = [discardedAt |-> FALSE, jobsFinishedAt |-> FALSE, finishedAt |-> FALSE]
                 ELSE /\ IF ~EnqueueAll
                            THEN /\ job' = (FirstReset(Cur)).job
                                 /\ enqueuedAt' = (FirstReset(Cur)).enqueuedAt
                                 /\ discardedAt' = (FirstReset(Cur)).discardedAt
                                 /\ jobsFinishedAt' = (FirstReset(Cur)).jobsFinishedAt
                                 /\ finishedAt' = (FirstReset(Cur)).finishedAt
                                 /\ cb' = (FirstReset(Cur)).cb
                                 /\ enq' = (FirstReset(Cur)).enq
                            ELSE /\ TRUE
                                 /\ UNCHANGED << job, enqueuedAt, discardedAt, 
                                                 jobsFinishedAt, finishedAt, 
                                                 cb, enq >>
                      /\ UNCHANGED << late, filling, openDiscard, mem >>
           /\ pc' = [pc EXCEPT !["enqueuer"] = "AddJobs"]
           /\ UNCHANGED << exists, opens, retried, due, missing, kills, 
                           elsewhere, toAdd >>

AddJobs == /\ pc["enqueuer"] = "AddJobs"
           /\ IF toAdd # {}
                 THEN /\ \E j \in toAdd:
                           /\ \/ /\ job' = [job EXCEPT ![j] = "queued"]
                              \/ /\ Rejectable
                                 /\ job' = job
                           /\ toAdd' = toAdd \ {j}
                      /\ pc' = [pc EXCEPT !["enqueuer"] = "AddJobs"]
                 ELSE /\ pc' = [pc EXCEPT !["enqueuer"] = "Final"]
                      /\ UNCHANGED << job, toAdd >>
           /\ UNCHANGED << late, enqueuedAt, discardedAt, jobsFinishedAt, 
                           finishedAt, exists, opens, filling, cb, enq, 
                           openDiscard, retried, mem, due, missing, kills, 
                           elsewhere >>

Final == /\ pc["enqueuer"] = "Final"
         /\ opens' = opens + 1
         /\ filling' = FALSE
         /\ IF EnqueueAll /\ Mutant = "enqueue_all_no_pass"
               THEN /\ enqueuedAt' = TRUE
                    /\ UNCHANGED << job, discardedAt, jobsFinishedAt, 
                                    finishedAt, cb, enq, mem >>
               ELSE /\ job' = (PassOn(Sweeper, [Cur EXCEPT !.enqueuedAt = TRUE], TRUE)).job
                    /\ enqueuedAt' = (PassOn(Sweeper, [Cur EXCEPT !.enqueuedAt = TRUE], TRUE)).enqueuedAt
                    /\ discardedAt' = (PassOn(Sweeper, [Cur EXCEPT !.enqueuedAt = TRUE], TRUE)).discardedAt
                    /\ jobsFinishedAt' = (PassOn(Sweeper, [Cur EXCEPT !.enqueuedAt = TRUE], TRUE)).jobsFinishedAt
                    /\ finishedAt' = (PassOn(Sweeper, [Cur EXCEPT !.enqueuedAt = TRUE], TRUE)).finishedAt
                    /\ cb' = (PassOn(Sweeper, [Cur EXCEPT !.enqueuedAt = TRUE], TRUE)).cb
                    /\ enq' = (PassOn(Sweeper, [Cur EXCEPT !.enqueuedAt = TRUE], TRUE)).enq
                    /\ mem' = IF Stale THEN Columns(PassOn(Sweeper, [Cur EXCEPT !.enqueuedAt = TRUE], TRUE)) ELSE mem
         /\ pc' = [pc EXCEPT !["enqueuer"] = "Enqueue"]
         /\ UNCHANGED << late, exists, openDiscard, retried, due, missing, 
                         kills, elsewhere, toAdd >>

enqueuer == Enqueue \/ AddJobs \/ Final

Retry == /\ pc["retrier"] = "Retry"
         /\ /\ retried < Retries /\ exists /\ ~filling
            /\ \E j \in AllJobs : job[j] = "discarded"
         /\ retried' = retried + 1
         /\ late' = {}
         /\ openDiscard' = FALSE
         /\ IF Mutant = "retry_after_commit"
               THEN /\ job' = (RetryReset(Cur)).job
                    /\ enqueuedAt' = (RetryReset(Cur)).enqueuedAt
                    /\ discardedAt' = (RetryReset(Cur)).discardedAt
                    /\ jobsFinishedAt' = (RetryReset(Cur)).jobsFinishedAt
                    /\ finishedAt' = (RetryReset(Cur)).finishedAt
                    /\ cb' = (RetryReset(Cur)).cb
                    /\ enq' = (RetryReset(Cur)).enq
                    /\ filling' = TRUE
                    /\ pc' = [pc EXCEPT !["retrier"] = "RetryJobs"]
                    /\ mem' = mem
               ELSE /\ job' = (PassOn(Sweeper, Retried(RetryReset(Cur)), FALSE)).job
                    /\ enqueuedAt' = (PassOn(Sweeper, Retried(RetryReset(Cur)), FALSE)).enqueuedAt
                    /\ discardedAt' = (PassOn(Sweeper, Retried(RetryReset(Cur)), FALSE)).discardedAt
                    /\ jobsFinishedAt' = (PassOn(Sweeper, Retried(RetryReset(Cur)), FALSE)).jobsFinishedAt
                    /\ finishedAt' = (PassOn(Sweeper, Retried(RetryReset(Cur)), FALSE)).finishedAt
                    /\ cb' = (PassOn(Sweeper, Retried(RetryReset(Cur)), FALSE)).cb
                    /\ enq' = (PassOn(Sweeper, Retried(RetryReset(Cur)), FALSE)).enq
                    /\ mem' = IF Stale THEN Columns(PassOn(Sweeper, Retried(RetryReset(Cur)), FALSE)) ELSE mem
                    /\ pc' = [pc EXCEPT !["retrier"] = "RetryDone"]
                    /\ UNCHANGED filling
         /\ UNCHANGED << exists, opens, due, missing, kills, elsewhere, toAdd >>

RetryJobs == /\ pc["retrier"] = "RetryJobs"
             /\ job' = (PassOn(Sweeper, Retried(Cur), FALSE)).job
             /\ enqueuedAt' = (PassOn(Sweeper, Retried(Cur), FALSE)).enqueuedAt
             /\ discardedAt' = (PassOn(Sweeper, Retried(Cur), FALSE)).discardedAt
             /\ jobsFinishedAt' = (PassOn(Sweeper, Retried(Cur), FALSE)).jobsFinishedAt
             /\ finishedAt' = (PassOn(Sweeper, Retried(Cur), FALSE)).finishedAt
             /\ cb' = (PassOn(Sweeper, Retried(Cur), FALSE)).cb
             /\ enq' = (PassOn(Sweeper, Retried(Cur), FALSE)).enq
             /\ filling' = FALSE
             /\ pc' = [pc EXCEPT !["retrier"] = "RetryDone"]
             /\ UNCHANGED << late, exists, opens, openDiscard, retried, mem, 
                             due, missing, kills, elsewhere, toAdd >>

RetryDone == /\ pc["retrier"] = "RetryDone"
             /\ TRUE
             /\ pc' = [pc EXCEPT !["retrier"] = "Done"]
             /\ UNCHANGED << job, late, enqueuedAt, discardedAt, 
                             jobsFinishedAt, finishedAt, exists, opens, 
                             filling, cb, enq, openDiscard, retried, mem, due, 
                             missing, kills, elsewhere, toAdd >>

retrier == Retry \/ RetryJobs \/ RetryDone

RetryOne == /\ pc["jobRetrier"] = "RetryOne"
            /\ RetryJob /\ exists /\ ~filling /\ \E j \in AllJobs : job[j] = "discarded"
            /\ \E j \in {k \in AllJobs : job[k] = "discarded"}:
                 IF jobsFinishedAt /\ Mutant # "retry_job_no_reopen"
                    THEN /\ job' = ([RetryReset(Cur) EXCEPT !.job = [job EXCEPT ![j] = "queued"]]).job
                         /\ enqueuedAt' = ([RetryReset(Cur) EXCEPT !.job = [job' EXCEPT ![j] = "queued"]]).enqueuedAt
                         /\ discardedAt' = ([RetryReset(Cur) EXCEPT !.job = [job' EXCEPT ![j] = "queued"]]).discardedAt
                         /\ jobsFinishedAt' = ([RetryReset(Cur) EXCEPT !.job = [job' EXCEPT ![j] = "queued"]]).jobsFinishedAt
                         /\ finishedAt' = ([RetryReset(Cur) EXCEPT !.job = [job' EXCEPT ![j] = "queued"]]).finishedAt
                         /\ cb' = ([RetryReset(Cur) EXCEPT !.job = [job' EXCEPT ![j] = "queued"]]).cb
                         /\ enq' = ([RetryReset(Cur) EXCEPT !.job = [job' EXCEPT ![j] = "queued"]]).enq
                         /\ late' = {}
                         /\ openDiscard' = FALSE
                    ELSE /\ job' = [job EXCEPT ![j] = "queued"]
                         /\ UNCHANGED << late, enqueuedAt, discardedAt, 
                                         jobsFinishedAt, finishedAt, cb, enq, 
                                         openDiscard >>
            /\ pc' = [pc EXCEPT !["jobRetrier"] = "Done"]
            /\ UNCHANGED << exists, opens, filling, retried, mem, due, missing, 
                            kills, elsewhere, toAdd >>

jobRetrier == RetryOne

Reload == /\ pc["holder"] = "Reload"
          /\ Stale
          /\ mem' = Columns(Cur)
          /\ pc' = [pc EXCEPT !["holder"] = "Reload"]
          /\ UNCHANGED << job, late, enqueuedAt, discardedAt, jobsFinishedAt, 
                          finishedAt, exists, opens, filling, cb, enq, 
                          openDiscard, retried, due, missing, kills, elsewhere, 
                          toAdd >>

holder == Reload

Sweep == /\ pc[Sweeper] = "Sweep"
         /\ Sweeps /\ exists /\ ~finishedAt
         /\ job' = (PassOn(Sweeper, Cur, FALSE)).job
         /\ enqueuedAt' = (PassOn(Sweeper, Cur, FALSE)).enqueuedAt
         /\ discardedAt' = (PassOn(Sweeper, Cur, FALSE)).discardedAt
         /\ jobsFinishedAt' = (PassOn(Sweeper, Cur, FALSE)).jobsFinishedAt
         /\ finishedAt' = (PassOn(Sweeper, Cur, FALSE)).finishedAt
         /\ cb' = (PassOn(Sweeper, Cur, FALSE)).cb
         /\ enq' = (PassOn(Sweeper, Cur, FALSE)).enq
         /\ pc' = [pc EXCEPT ![Sweeper] = "Sweep"]
         /\ UNCHANGED << late, exists, opens, filling, openDiscard, retried, 
                         mem, due, missing, kills, elsewhere, toAdd >>

sweeper == Sweep

Clean == /\ pc["cleanup"] = "Clean"
         /\ exists /\ finishedAt
         /\ exists' = FALSE
         /\ pc' = [pc EXCEPT !["cleanup"] = "Done"]
         /\ UNCHANGED << job, late, enqueuedAt, discardedAt, jobsFinishedAt, 
                         finishedAt, opens, filling, cb, enq, openDiscard, 
                         retried, mem, due, missing, kills, elsewhere, toAdd >>

cleanup == Clean

Trouble == /\ pc["trouble"] = "Trouble"
           /\ kills < MaxKills
           /\ \E t \in Tasks:
                /\ due[t]
                /\ due' = [due EXCEPT ![t] = FALSE]
           /\ kills' = kills + 1
           /\ pc' = [pc EXCEPT !["trouble"] = "Trouble"]
           /\ UNCHANGED << job, late, enqueuedAt, discardedAt, jobsFinishedAt, 
                           finishedAt, exists, opens, filling, cb, enq, 
                           openDiscard, retried, mem, missing, elsewhere, 
                           toAdd >>

trouble == Trouble

Next == enqueuer \/ retrier \/ jobRetrier \/ holder \/ sweeper \/ cleanup
           \/ trouble
           \/ (\E self \in AllJobs: member(self))
           \/ (\E self \in Events: callback(self))

Spec == /\ Init /\ [][Next]_vars
        /\ \A self \in AllJobs : WF_vars(member(self))
        /\ \A self \in Events : WF_vars(callback(self))
        /\ WF_vars(enqueuer)
        /\ WF_vars(retrier)
        /\ WF_vars(jobRetrier)
        /\ WF_vars(sweeper)

\* END TRANSLATION

FairSpec == Spec

\* --- states that must be reachable, each stated as its denial ---

NeverReopened        == opens <= 1
NeverLate            == late = {}
NeverFinished        == ~finishedAt
NeverDeleted         == exists
NeverDiscardCallback == enq["discard"] = 0
NeverSuccessCallback == enq["success"] = 0
NeverCallbackRan     == \A e \in Events : cb[e] # "done"
NeverRetried         == retried = 0
NeverAllAdded        == \E j \in EnqueuedJobs : job[j] # "succeeded"
NeverRejected        == ~(finishedAt /\ \E j \in EnqueuedJobs : job[j] = "absent")
NeverJobRetried      == \A j \in AllJobs : ~(job[j] = "succeeded" /\ openDiscard = FALSE /\ enq["success"] > 0 /\ RetryJob /\ pc["jobRetrier"] = "Done")
NeverStaleReset      == ~(retried > 0 /\ mem.discardedAt)
=============================================================================
