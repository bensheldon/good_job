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
  JobRetries,   \* how many times Job#retry_job may be called on a discarded job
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
  \* was enqueued since the batch was opened, whether a job of the batch was
  \* discarded since then, and whether one was discarded while no other job
  \* of the batch was discarded, which makes on_discard due
  enq = [e \in Events |-> 0],
  openDiscard = FALSE,
  discardDue = FALSE,
  \* the round: the first enqueue starts round 1, with the jobs added before
  \* it, and every later enqueue starts a fresh one. For each discarded job,
  \* the round in which it was discarded, which the code tells apart by
  \* comparing its finished_at with the batch's discarded_at.
  round = 1,
  discIn = [j \in AllJobs |-> 0],
  \* only in the mutant discard_callback_after_unlock: discarded jobs whose
  \* worker still has to enqueue on_discard
  owed = {},
  retried = 0,
  jobRetried = 0,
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
  \* on_discard may also run again after Job#retry_job cleared the batch's
  \* discard mark, as it does after Batch#retry.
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

  \* A job of the batch that was discarded in this round and is discarded now.
  \* A retried job is not, until it is discarded again, and then it counts in
  \* this round.
  AnyDiscarded == \E j \in Members : job[j] = "discarded" /\ discIn[j] = round

  \* Within a round, on_success never runs while one of the round's jobs is
  \* discarded. That holds after a retry. A discard from an earlier round does
  \* not count.
  SuccessMeansNoneDiscarded == enq["success"] > 0 => ~AnyDiscarded

  \* on_discard means that a job was discarded since the batch was opened. A
  \* job that stays discarded does not run on_discard again.
  DiscardCallbackMeansDiscard == enq["discard"] > 0 => openDiscard

  \* on_discard runs each time the batch goes from having no discarded job to
  \* having one, and not for a discard while another job stays discarded.
  DiscardOnFirst == enq["discard"] > 0 => discardDue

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
         /\ OnDiscard /\ discardDue => enq["discard"] >= 1
         /\ OnSuccess /\ ~AnyDiscarded => enq["success"] >= 1)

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
    /\ enq \in [Events -> Nat] /\ openDiscard \in BOOLEAN /\ discardDue \in BOOLEAN
    /\ jobRetried \in 0..JobRetries
    /\ round \in Nat /\ discIn \in [AllJobs -> Nat] /\ owed \subseteq AllJobs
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
        again     == Mutant = "discard_while_marked" /\ isDiscard /\ counts /\ st.discardedAt
        callNow   == /\ marks \/ again
                     /\ OnDiscard /\ Mutant # "no_discard_callback"
                     /\ Mutant # "discard_callback_after_unlock"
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
  \* discards in the mutant discard_in_pass, which is how today's code does it.
  PassOn(t, st, final) ==
    LET isE     == st.enqueuedAt \/ Mutant = "callbacks_while_filling"
        found   == Mutant = "discard_in_pass" /\ t \in AllJobs /\ st.job[t] = "discarded"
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

  \* Whether another job of the batch than t is discarded. The batch's lock is
  \* held, so this is one query that nothing can change under it.
  OthersDiscarded(st, t) == \E k \in AllJobs \ {t} : st.job[k] = "discarded" /\ discIn[k] = round

  \* For the properties: job t is discarded while no other job of the batch is.
  \* Only in the mutant discard_callback_after_unlock: the save marked the
  \* batch, and leaves on_discard to the worker.
  Owes(t, outcome) ==
    /\ Mutant = "discard_callback_after_unlock" /\ OnDiscard
    /\ outcome = "discarded" /\ t \notin late /\ ~discardedAt /\ enqueuedAt

  FirstDiscard(t) == ~\E k \in Members \ {t} : job[k] = "discarded" /\ discIn[k] = round

  \* Batch#enqueue: the first transaction. On a batch that was enqueued
  \* before, it starts a fresh round: it clears enqueued_at, discarded_at,
  \* jobs_finished_at and finished_at. The first enqueue clears nothing, so a
  \* discard from while the batch was filled counts in the first round.
  EnqueueReset(st) ==
    LET clear == IF st.enqueuedAt THEN Mutant # "keep_discard_on_reopen"
                                  ELSE Mutant = "reset_clears_filling_discard"
    IN [st EXCEPT !.enqueuedAt = st.enqueuedAt /\ Mutant = "keep_enqueued_at",
                  !.discardedAt = st.discardedAt /\ ~clear,
                  !.jobsFinishedAt = FALSE, !.finishedAt = FALSE,
                  !.enq = IF st.enqueuedAt THEN [e \in Events |-> 0] ELSE st.enq]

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
      discardDue := discardDue \/ (outcome = "discarded" /\ self \notin late /\ FirstDiscard(self));
      discIn[self] := IF outcome = "discarded" THEN round ELSE discIn[self];
      owed := IF Owes(self, outcome) THEN owed \cup {self} ELSE owed;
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
      owed := IF Owes(self, "discarded") THEN owed \cup {self} ELSE owed;
    end if;
    openDiscard := openDiscard \/ self \notin late;
    discardDue := discardDue \/ (self \notin late /\ FirstDiscard(self));
    discIn[self] := round;
  end either;
Pass:
  \* The perform_unlocked callback: the worker's pass over the batch that the
  \* job is in now.
  await due[self];
  due[self] := FALSE;
  if exists /\ ~(Mutant = "pass_old_batch" /\ elsewhere) then
    if self \in owed then
      \* Only in the mutant: the worker enqueues on_discard after the job is
      \* unlocked, and then makes its pass.
      apply(PassOn(self, Enqueued(Cur, IF OnDiscard THEN {"discard"} ELSE {}), FALSE));
    else
      apply(PassOn(self, Cur, FALSE));
    end if;
  end if;
  owed := owed \ {self};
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
      \* A batch that was enqueued before. The first transaction starts a
      \* fresh round.
      apply(EnqueueReset(Cur));
      round := round + 1;
      filling := TRUE;
      late := {};
      openDiscard := FALSE;
      discardDue := FALSE;
      \* The instance now holds nil for every column that it set, even one
      \* that the update skipped.
      mem := [discardedAt |-> FALSE, jobsFinishedAt |-> FALSE, finishedAt |-> FALSE];
    elsif ~EnqueueAll then
      \* A batch that is still being filled was saved by `add`, so it gets
      \* the same first transaction.
      apply(EnqueueReset(Cur));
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
      \* on_discard runs for a discard that happened while the batch was filled.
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
  discardDue := FALSE;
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

\* Whoever calls Job#retry_job on a discarded job of the batch, as the
\* dashboard does. In the same transaction, under the batch's lock, it clears
\* discarded_at if no other job of the batch is discarded, and it opens the
\* batch again if the batch's jobs had finished, as Batch#retry does.
fair process jobRetrier = "jobRetrier"
begin
RetryOne:
  while jobRetried < JobRetries do
    \* It may be called while the batch is still being filled, too.
    await exists /\ \E j \in AllJobs : job[j] = "discarded";
    jobRetried := jobRetried + 1;
    with j \in {k \in AllJobs : job[k] = "discarded"},
         reopen = jobsFinishedAt,
         marked = discardedAt,
         clear = CASE Mutant = "retry_job_clears_always" -> TRUE
                   [] Mutant = "retry_job_keeps_mark" -> jobsFinishedAt /\ ~OthersDiscarded(Cur, j)
                   [] OTHER -> ~OthersDiscarded(Cur, j) do
      if Mutant = "retry_job_no_reopen" then
        job[j] := "queued";
      else
        apply([Cur EXCEPT !.job = [job EXCEPT ![j] = "queued"],
                          !.discardedAt = marked /\ ~clear,
                          !.jobsFinishedAt = jobsFinishedAt /\ ~reopen,
                          !.finishedAt = finishedAt /\ ~reopen,
                          !.enq = CASE reopen -> [e \in Events |-> 0]
                                    [] clear /\ marked -> [enq EXCEPT !["discard"] = 0]
                                    [] OTHER -> enq]);
        if reopen then
          late := {};
          openDiscard := FALSE;
        end if;
        \* on_discard is due again only for a new discard.
        discardDue := discardDue /\ ~reopen /\ ~(clear /\ marked);
      end if;
    end with;
  end while;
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
\* BEGIN TRANSLATION (chksum(pcal) = "73087917" /\ chksum(tla) = "55779ab0")
VARIABLES job, late, enqueuedAt, discardedAt, jobsFinishedAt, finishedAt, 
          exists, opens, filling, cb, enq, openDiscard, discardDue, round, 
          discIn, owed, retried, jobRetried, mem, due, missing, kills, pc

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




AnyDiscarded == \E j \in Members : job[j] = "discarded" /\ discIn[j] = round




SuccessMeansNoneDiscarded == enq["success"] > 0 => ~AnyDiscarded



DiscardCallbackMeansDiscard == enq["discard"] > 0 => openDiscard



DiscardOnFirst == enq["discard"] > 0 => discardDue


FinishedAfterCallbacks == finishedAt => Outstanding = {}


CallbackFindsBatch == ~missing


EventuallyJobsFinished == <>[]jobsFinishedAt


EventuallyCallbacks ==
  <>[](/\ JobsDone
       /\ OnFinish => enq["finish"] >= 1
       /\ OnDiscard /\ discardDue => enq["discard"] >= 1
       /\ OnSuccess /\ ~AnyDiscarded => enq["success"] >= 1)


EventuallyFinished == <>[]finishedAt




TypeOK ==
  /\ job \in [AllJobs -> {"absent", "queued", "succeeded", "discarded"}]
  /\ late \subseteq LateJobs
  /\ enqueuedAt \in BOOLEAN /\ discardedAt \in BOOLEAN
  /\ jobsFinishedAt \in BOOLEAN /\ finishedAt \in BOOLEAN /\ exists \in BOOLEAN
  /\ opens \in 0..MaxOpens /\ filling \in BOOLEAN /\ retried \in 0..Retries
  /\ cb \in [Events -> {"none", "pending", "queued", "done"}]
  /\ enq \in [Events -> Nat] /\ openDiscard \in BOOLEAN /\ discardDue \in BOOLEAN
  /\ jobRetried \in 0..JobRetries
  /\ round \in Nat /\ discIn \in [AllJobs -> Nat] /\ owed \subseteq AllJobs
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
      again     == Mutant = "discard_while_marked" /\ isDiscard /\ counts /\ st.discardedAt
      callNow   == /\ marks \/ again
                   /\ OnDiscard /\ Mutant # "no_discard_callback"
                   /\ Mutant # "discard_callback_after_unlock"
                   /\ st.enqueuedAt \/ Mutant = "callbacks_while_filling"
      saved     == [st EXCEPT !.job = [st.job EXCEPT ![t] = outcome],
                              !.discardedAt = st.discardedAt \/ marks]
  IN Enqueued(saved, IF callNow THEN {"discard"} ELSE {})

AllDone(jobs) ==
  IF Mutant = "callbacks_before_jobs" THEN \E j \in AllJobs : jobs[j] \notin {"queued", "absent"}
                                      ELSE \A j \in AllJobs : jobs[j] # "queued"






PassOn(t, st, final) ==
  LET isE     == st.enqueuedAt \/ Mutant = "callbacks_while_filling"
      found   == Mutant = "discard_in_pass" /\ t \in AllJobs /\ st.job[t] = "discarded"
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



OthersDiscarded(st, t) == \E k \in AllJobs \ {t} : st.job[k] = "discarded" /\ discIn[k] = round




Owes(t, outcome) ==
  /\ Mutant = "discard_callback_after_unlock" /\ OnDiscard
  /\ outcome = "discarded" /\ t \notin late /\ ~discardedAt /\ enqueuedAt

FirstDiscard(t) == ~\E k \in Members \ {t} : job[k] = "discarded" /\ discIn[k] = round





EnqueueReset(st) ==
  LET clear == IF st.enqueuedAt THEN Mutant # "keep_discard_on_reopen"
                                ELSE Mutant = "reset_clears_filling_discard"
  IN [st EXCEPT !.enqueuedAt = st.enqueuedAt /\ Mutant = "keep_enqueued_at",
                !.discardedAt = st.discardedAt /\ ~clear,
                !.jobsFinishedAt = FALSE, !.finishedAt = FALSE,
                !.enq = IF st.enqueuedAt THEN [e \in Events |-> 0] ELSE st.enq]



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
           exists, opens, filling, cb, enq, openDiscard, discardDue, round, 
           discIn, owed, retried, jobRetried, mem, due, missing, kills, pc, 
           elsewhere, toAdd >>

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
        /\ discardDue = FALSE
        /\ round = 1
        /\ discIn = [j \in AllJobs |-> 0]
        /\ owed = {}
        /\ retried = 0
        /\ jobRetried = 0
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
                              openDiscard, discardDue, round, discIn, owed, 
                              retried, jobRetried, mem, due, missing, kills, 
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
                            /\ discardDue' = (discardDue \/ (outcome = "discarded" /\ self \notin late /\ FirstDiscard(self)))
                            /\ discIn' = [discIn EXCEPT ![self] = IF outcome = "discarded" THEN round ELSE discIn[self]]
                            /\ owed' = (IF Owes(self, outcome) THEN owed \cup {self} ELSE owed)
                       /\ due' = [due EXCEPT ![self] = TRUE]
                    \/ /\ Dashboard
                       /\ IF Mutant = "dashboard_skips_batch"
                             THEN /\ job' = [job EXCEPT ![self] = "discarded"]
                                  /\ UNCHANGED << enqueuedAt, discardedAt, 
                                                  jobsFinishedAt, finishedAt, 
                                                  cb, enq, owed, due >>
                             ELSE /\ job' = (Save(self, "discarded", Cur)).job
                                  /\ enqueuedAt' = (Save(self, "discarded", Cur)).enqueuedAt
                                  /\ discardedAt' = (Save(self, "discarded", Cur)).discardedAt
                                  /\ jobsFinishedAt' = (Save(self, "discarded", Cur)).jobsFinishedAt
                                  /\ finishedAt' = (Save(self, "discarded", Cur)).finishedAt
                                  /\ cb' = (Save(self, "discarded", Cur)).cb
                                  /\ enq' = (Save(self, "discarded", Cur)).enq
                                  /\ due' = [due EXCEPT ![self] = TRUE]
                                  /\ owed' = (IF Owes(self, "discarded") THEN owed \cup {self} ELSE owed)
                       /\ openDiscard' = (openDiscard \/ self \notin late)
                       /\ discardDue' = (discardDue \/ (self \notin late /\ FirstDiscard(self)))
                       /\ discIn' = [discIn EXCEPT ![self] = round]
                 /\ pc' = [pc EXCEPT ![self] = "Pass"]
                 /\ UNCHANGED << late, exists, opens, filling, round, retried, 
                                 jobRetried, mem, missing, kills, elsewhere, 
                                 toAdd >>

Pass(self) == /\ pc[self] = "Pass"
              /\ due[self]
              /\ due' = [due EXCEPT ![self] = FALSE]
              /\ IF exists /\ ~(Mutant = "pass_old_batch" /\ elsewhere[self])
                    THEN /\ IF self \in owed
                               THEN /\ job' = (PassOn(self, Enqueued(Cur, IF OnDiscard THEN {"discard"} ELSE {}), FALSE)).job
                                    /\ enqueuedAt' = (PassOn(self, Enqueued(Cur, IF OnDiscard THEN {"discard"} ELSE {}), FALSE)).enqueuedAt
                                    /\ discardedAt' = (PassOn(self, Enqueued(Cur, IF OnDiscard THEN {"discard"} ELSE {}), FALSE)).discardedAt
                                    /\ jobsFinishedAt' = (PassOn(self, Enqueued(Cur, IF OnDiscard THEN {"discard"} ELSE {}), FALSE)).jobsFinishedAt
                                    /\ finishedAt' = (PassOn(self, Enqueued(Cur, IF OnDiscard THEN {"discard"} ELSE {}), FALSE)).finishedAt
                                    /\ cb' = (PassOn(self, Enqueued(Cur, IF OnDiscard THEN {"discard"} ELSE {}), FALSE)).cb
                                    /\ enq' = (PassOn(self, Enqueued(Cur, IF OnDiscard THEN {"discard"} ELSE {}), FALSE)).enq
                               ELSE /\ job' = (PassOn(self, Cur, FALSE)).job
                                    /\ enqueuedAt' = (PassOn(self, Cur, FALSE)).enqueuedAt
                                    /\ discardedAt' = (PassOn(self, Cur, FALSE)).discardedAt
                                    /\ jobsFinishedAt' = (PassOn(self, Cur, FALSE)).jobsFinishedAt
                                    /\ finishedAt' = (PassOn(self, Cur, FALSE)).finishedAt
                                    /\ cb' = (PassOn(self, Cur, FALSE)).cb
                                    /\ enq' = (PassOn(self, Cur, FALSE)).enq
                    ELSE /\ TRUE
                         /\ UNCHANGED << job, enqueuedAt, discardedAt, 
                                         jobsFinishedAt, finishedAt, cb, enq >>
              /\ owed' = owed \ {self}
              /\ pc' = [pc EXCEPT ![self] = "Perform"]
              /\ UNCHANGED << late, exists, opens, filling, openDiscard, 
                              discardDue, round, discIn, retried, jobRetried, 
                              mem, missing, kills, elsewhere, toAdd >>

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
                                  discardDue, round, discIn, owed, retried, 
                                  jobRetried, mem, kills, elsewhere, toAdd >>

callback(self) == Callback(self)

Enqueue == /\ pc["enqueuer"] = "Enqueue"
           /\ exists /\ opens < MaxOpens /\ (opens = 0 \/ ~filling)
           /\ IF opens > 0
                 THEN /\ job' = (EnqueueReset(Cur)).job
                      /\ enqueuedAt' = (EnqueueReset(Cur)).enqueuedAt
                      /\ discardedAt' = (EnqueueReset(Cur)).discardedAt
                      /\ jobsFinishedAt' = (EnqueueReset(Cur)).jobsFinishedAt
                      /\ finishedAt' = (EnqueueReset(Cur)).finishedAt
                      /\ cb' = (EnqueueReset(Cur)).cb
                      /\ enq' = (EnqueueReset(Cur)).enq
                      /\ round' = round + 1
                      /\ filling' = TRUE
                      /\ late' = {}
                      /\ openDiscard' = FALSE
                      /\ discardDue' = FALSE
                      /\ mem' = [discardedAt |-> FALSE, jobsFinishedAt |-> FALSE, finishedAt |-> FALSE]
                 ELSE /\ IF ~EnqueueAll
                            THEN /\ job' = (EnqueueReset(Cur)).job
                                 /\ enqueuedAt' = (EnqueueReset(Cur)).enqueuedAt
                                 /\ discardedAt' = (EnqueueReset(Cur)).discardedAt
                                 /\ jobsFinishedAt' = (EnqueueReset(Cur)).jobsFinishedAt
                                 /\ finishedAt' = (EnqueueReset(Cur)).finishedAt
                                 /\ cb' = (EnqueueReset(Cur)).cb
                                 /\ enq' = (EnqueueReset(Cur)).enq
                            ELSE /\ TRUE
                                 /\ UNCHANGED << job, enqueuedAt, discardedAt, 
                                                 jobsFinishedAt, finishedAt, 
                                                 cb, enq >>
                      /\ UNCHANGED << late, filling, openDiscard, discardDue, 
                                      round, mem >>
           /\ pc' = [pc EXCEPT !["enqueuer"] = "AddJobs"]
           /\ UNCHANGED << exists, opens, discIn, owed, retried, jobRetried, 
                           due, missing, kills, elsewhere, toAdd >>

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
                           openDiscard, discardDue, round, discIn, owed, 
                           retried, jobRetried, mem, due, missing, kills, 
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
         /\ UNCHANGED << late, exists, openDiscard, discardDue, round, discIn, 
                         owed, retried, jobRetried, due, missing, kills, 
                         elsewhere, toAdd >>

enqueuer == Enqueue \/ AddJobs \/ Final

Retry == /\ pc["retrier"] = "Retry"
         /\ /\ retried < Retries /\ exists /\ ~filling
            /\ \E j \in AllJobs : job[j] = "discarded"
         /\ retried' = retried + 1
         /\ late' = {}
         /\ openDiscard' = FALSE
         /\ discardDue' = FALSE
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
         /\ UNCHANGED << exists, opens, round, discIn, owed, jobRetried, due, 
                         missing, kills, elsewhere, toAdd >>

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
             /\ UNCHANGED << late, exists, opens, openDiscard, discardDue, 
                             round, discIn, owed, retried, jobRetried, mem, 
                             due, missing, kills, elsewhere, toAdd >>

RetryDone == /\ pc["retrier"] = "RetryDone"
             /\ TRUE
             /\ pc' = [pc EXCEPT !["retrier"] = "Done"]
             /\ UNCHANGED << job, late, enqueuedAt, discardedAt, 
                             jobsFinishedAt, finishedAt, exists, opens, 
                             filling, cb, enq, openDiscard, discardDue, round, 
                             discIn, owed, retried, jobRetried, mem, due, 
                             missing, kills, elsewhere, toAdd >>

retrier == Retry \/ RetryJobs \/ RetryDone

RetryOne == /\ pc["jobRetrier"] = "RetryOne"
            /\ IF jobRetried < JobRetries
                  THEN /\ exists /\ \E j \in AllJobs : job[j] = "discarded"
                       /\ jobRetried' = jobRetried + 1
                       /\ \E j \in {k \in AllJobs : job[k] = "discarded"}:
                            LET reopen == jobsFinishedAt IN
                              LET marked == discardedAt IN
                                LET clear == CASE Mutant = "retry_job_clears_always" -> TRUE
                                               [] Mutant = "retry_job_keeps_mark" -> jobsFinishedAt /\ ~OthersDiscarded(Cur, j)
                                               [] OTHER -> ~OthersDiscarded(Cur, j) IN
                                  IF Mutant = "retry_job_no_reopen"
                                     THEN /\ job' = [job EXCEPT ![j] = "queued"]
                                          /\ UNCHANGED << late, enqueuedAt, 
                                                          discardedAt, 
                                                          jobsFinishedAt, 
                                                          finishedAt, cb, enq, 
                                                          openDiscard, 
                                                          discardDue >>
                                     ELSE /\ job' = ([Cur EXCEPT !.job = [job EXCEPT ![j] = "queued"],
                                                                 !.discardedAt = marked /\ ~clear,
                                                                 !.jobsFinishedAt = jobsFinishedAt /\ ~reopen,
                                                                 !.finishedAt = finishedAt /\ ~reopen,
                                                                 !.enq = CASE reopen -> [e \in Events |-> 0]
                                                                           [] clear /\ marked -> [enq EXCEPT !["discard"] = 0]
                                                                           [] OTHER -> enq]).job
                                          /\ enqueuedAt' = ([Cur EXCEPT !.job = [job' EXCEPT ![j] = "queued"],
                                                                        !.discardedAt = marked /\ ~clear,
                                                                        !.jobsFinishedAt = jobsFinishedAt /\ ~reopen,
                                                                        !.finishedAt = finishedAt /\ ~reopen,
                                                                        !.enq = CASE reopen -> [e \in Events |-> 0]
                                                                                  [] clear /\ marked -> [enq EXCEPT !["discard"] = 0]
                                                                                  [] OTHER -> enq]).enqueuedAt
                                          /\ discardedAt' = ([Cur EXCEPT !.job = [job' EXCEPT ![j] = "queued"],
                                                                         !.discardedAt = marked /\ ~clear,
                                                                         !.jobsFinishedAt = jobsFinishedAt /\ ~reopen,
                                                                         !.finishedAt = finishedAt /\ ~reopen,
                                                                         !.enq = CASE reopen -> [e \in Events |-> 0]
                                                                                   [] clear /\ marked -> [enq EXCEPT !["discard"] = 0]
                                                                                   [] OTHER -> enq]).discardedAt
                                          /\ jobsFinishedAt' = ([Cur EXCEPT !.job = [job' EXCEPT ![j] = "queued"],
                                                                            !.discardedAt = marked /\ ~clear,
                                                                            !.jobsFinishedAt = jobsFinishedAt /\ ~reopen,
                                                                            !.finishedAt = finishedAt /\ ~reopen,
                                                                            !.enq = CASE reopen -> [e \in Events |-> 0]
                                                                                      [] clear /\ marked -> [enq EXCEPT !["discard"] = 0]
                                                                                      [] OTHER -> enq]).jobsFinishedAt
                                          /\ finishedAt' = ([Cur EXCEPT !.job = [job' EXCEPT ![j] = "queued"],
                                                                        !.discardedAt = marked /\ ~clear,
                                                                        !.jobsFinishedAt = jobsFinishedAt' /\ ~reopen,
                                                                        !.finishedAt = finishedAt /\ ~reopen,
                                                                        !.enq = CASE reopen -> [e \in Events |-> 0]
                                                                                  [] clear /\ marked -> [enq EXCEPT !["discard"] = 0]
                                                                                  [] OTHER -> enq]).finishedAt
                                          /\ cb' = ([Cur EXCEPT !.job = [job' EXCEPT ![j] = "queued"],
                                                                !.discardedAt = marked /\ ~clear,
                                                                !.jobsFinishedAt = jobsFinishedAt' /\ ~reopen,
                                                                !.finishedAt = finishedAt' /\ ~reopen,
                                                                !.enq = CASE reopen -> [e \in Events |-> 0]
                                                                          [] clear /\ marked -> [enq EXCEPT !["discard"] = 0]
                                                                          [] OTHER -> enq]).cb
                                          /\ enq' = ([Cur EXCEPT !.job = [job' EXCEPT ![j] = "queued"],
                                                                 !.discardedAt = marked /\ ~clear,
                                                                 !.jobsFinishedAt = jobsFinishedAt' /\ ~reopen,
                                                                 !.finishedAt = finishedAt' /\ ~reopen,
                                                                 !.enq = CASE reopen -> [e \in Events |-> 0]
                                                                           [] clear /\ marked -> [enq EXCEPT !["discard"] = 0]
                                                                           [] OTHER -> enq]).enq
                                          /\ IF reopen
                                                THEN /\ late' = {}
                                                     /\ openDiscard' = FALSE
                                                ELSE /\ TRUE
                                                     /\ UNCHANGED << late, 
                                                                     openDiscard >>
                                          /\ discardDue' = (discardDue /\ ~reopen /\ ~(clear /\ marked))
                       /\ pc' = [pc EXCEPT !["jobRetrier"] = "RetryOne"]
                  ELSE /\ pc' = [pc EXCEPT !["jobRetrier"] = "Done"]
                       /\ UNCHANGED << job, late, enqueuedAt, discardedAt, 
                                       jobsFinishedAt, finishedAt, cb, enq, 
                                       openDiscard, discardDue, jobRetried >>
            /\ UNCHANGED << exists, opens, filling, round, discIn, owed, 
                            retried, mem, due, missing, kills, elsewhere, 
                            toAdd >>

jobRetrier == RetryOne

Reload == /\ pc["holder"] = "Reload"
          /\ Stale
          /\ mem' = Columns(Cur)
          /\ pc' = [pc EXCEPT !["holder"] = "Reload"]
          /\ UNCHANGED << job, late, enqueuedAt, discardedAt, jobsFinishedAt, 
                          finishedAt, exists, opens, filling, cb, enq, 
                          openDiscard, discardDue, round, discIn, owed, 
                          retried, jobRetried, due, missing, kills, elsewhere, 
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
         /\ UNCHANGED << late, exists, opens, filling, openDiscard, discardDue, 
                         round, discIn, owed, retried, jobRetried, mem, due, 
                         missing, kills, elsewhere, toAdd >>

sweeper == Sweep

Clean == /\ pc["cleanup"] = "Clean"
         /\ exists /\ finishedAt
         /\ exists' = FALSE
         /\ pc' = [pc EXCEPT !["cleanup"] = "Done"]
         /\ UNCHANGED << job, late, enqueuedAt, discardedAt, jobsFinishedAt, 
                         finishedAt, opens, filling, cb, enq, openDiscard, 
                         discardDue, round, discIn, owed, retried, jobRetried, 
                         mem, due, missing, kills, elsewhere, toAdd >>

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
                           openDiscard, discardDue, round, discIn, owed, 
                           retried, jobRetried, mem, missing, elsewhere, toAdd >>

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
NeverBothRetried     == ~(jobRetried = 2 /\ \A j \in Jobs : job[j] = "queued" /\ ~discardedAt /\ ~jobsFinishedAt)
NeverJobRetried      == ~(jobRetried = 2 /\ enq["success"] > 0)
NeverRetriedWhileFilling == ~(filling /\ jobRetried > 0 /\ ~discardedAt /\ \E j \in AllJobs : job[j] = "queued" /\ discIn[j] > 0)
NeverStaleReset      == ~(retried > 0 /\ mem.discardedAt)
=============================================================================
