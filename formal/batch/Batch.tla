-------------------------------- MODULE Batch --------------------------------
(* A specification of how we expect GoodJob to work: one batch whose jobs finish or are discarded in several
   threads. Each thread then makes its pass over the batch
   (BatchRecord#_continue_discard_or_finish), the callback jobs are enqueued
   and performed, and cleanup deletes a finished batch. Written in PlusCal.
   README.md maps each step to its Ruby method. Its invariants and properties are at the top of
   the algorithm, in the define block. *)
EXTENDS Naturals, FiniteSets

CONSTANTS
  Jobs,
  LateJobs,  \* jobs that are added to the batch with `add` while it runs
  Filling,   \* the batch starts out not enqueued yet, still being filled
  MaxOpens,  \* how many times the batch may be enqueued
  OnDiscard, OnSuccess, OnFinish,  \* which callbacks the batch has
  Deferred,  \* the callback job classes enqueue after the transaction commits
  MaxKills,  \* how many times a process may be killed between two of its steps
  Mutant     \* "none", or a deliberate break that some property must catch

Events  == {"discard", "success", "finish"}
AllJobs == Jobs \cup LateJobs
Tasks   == AllJobs \cup Events  \* each job, and each callback job, owes the batch one pass
Sweeper == "sweeper"

(* --algorithm Batch

variables
  \* each job: "absent" (not added yet), "queued", "succeeded" or "discarded"
  job = [j \in AllJobs |-> IF j \in Jobs THEN "queued" ELSE "absent"],
  late = {},                               \* the jobs added after jobs_finished_at was set
  \* good_job_batches columns
  enqueuedAt = ~Filling,
  discardedAt = FALSE, jobsFinishedAt = FALSE, finishedAt = FALSE,
  exists = TRUE,                           \* the batch's row
  opens = IF Filling THEN 0 ELSE 1,        \* how many times the batch was enqueued
  reopening = FALSE,                       \* an enqueue is between its two transactions
  \* each callback job: "none", "pending" (deferred, not inserted yet), "queued" or "done"
  cb = [e \in Events |-> "none"],
  enq = [e \in Events |-> 0],              \* how often each was enqueued since the batch was opened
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
  AnyDiscarded == \E j \in Members : job[j] = "discarded"
  \* The callback jobs that are owed or enqueued, and have not completed.
  Outstanding  == {e \in Events : cb[e] \in {"pending", "queued"}}

  \* Each callback is enqueued at most once for each time the batch is opened.
  CallbackOnce == \A e \in Events : enq[e] <= 1

  \* A batch that is still being filled runs no callbacks.
  NoCallbacksWhileFilling == opens = 0 => \A e \in Events : enq[e] = 0

  \* The batch says its jobs have finished only when they all have. on_success
  \* and on_finish are enqueued only once it says so, and it is finished only after.
  JobsFinishedRecorded ==
    /\ jobsFinishedAt => JobsDone
    /\ enq["success"] > 0 \/ enq["finish"] > 0 => jobsFinishedAt
    /\ finishedAt => jobsFinishedAt

  \* The batch says its jobs have finished in the end, once they have.
  EventuallyJobsFinished == <>jobsFinishedAt

  \* on_success and on_finish wait for every job.
  CallbacksAfterJobs == enq["success"] > 0 \/ enq["finish"] > 0 => JobsDone

  \* on_success means that no job was discarded.
  SuccessMeansNoneDiscarded == enq["success"] > 0 => ~AnyDiscarded

  \* on_discard means that a job was discarded.
  DiscardCallbackMeansDiscard == enq["discard"] > 0 => AnyDiscarded

  \* A batch is finished only once its callback jobs have completed.
  FinishedAfterCallbacks == finishedAt => Outstanding = {}

  \* A callback job finds its batch.
  CallbackFindsBatch == ~missing

  \* The callbacks that are due are enqueued in the end.
  EventuallyCallbacks ==
    <>(/\ JobsDone
       /\ OnFinish => enq["finish"] >= 1
       /\ OnDiscard /\ AnyDiscarded => enq["discard"] >= 1
       /\ OnSuccess /\ ~AnyDiscarded => enq["success"] >= 1)

  \* A batch whose jobs all finish is finished in the end.
  EventuallyFinished == <>finishedAt

  \* The type invariant: every variable holds the kind of value that it should.
  \* This is not from README.md. It is the customary first check of a TLA+
  \* specification, and it catches mistakes in the specification itself.
  TypeOK ==
    /\ job \in [AllJobs -> {"absent", "queued", "succeeded", "discarded"}]
    /\ late \subseteq LateJobs
    /\ enqueuedAt \in BOOLEAN /\ discardedAt \in BOOLEAN
    /\ jobsFinishedAt \in BOOLEAN /\ finishedAt \in BOOLEAN /\ exists \in BOOLEAN
    /\ opens \in 0..MaxOpens /\ reopening \in BOOLEAN
    /\ cb \in [Events -> {"none", "pending", "queued", "done"}]
    /\ enq \in [Events -> Nat]
    /\ due \in [Tasks -> BOOLEAN]
    /\ missing \in BOOLEAN /\ kills \in 0..MaxKills

  \* ==========================================================================
  \* Helpers for the steps below.
  \* ==========================================================================

  \* What one pass decides, given the columns as it finds them. A pass is one
  \* transaction under the batch's advisory lock.

  \* A job that was added late does not count.
  Counted == IF Mutant # "count_late_jobs" THEN AllJobs \ late ELSE AllJobs

  \* A pass reads discards from the batch's jobs, not from the job it was
  \* called for.
  SawDiscard(t) ==
    IF Mutant # "ignore_discards"
      THEN \E j \in Counted : job[j] = "discarded"
      ELSE t \in AllJobs /\ job[t] = "discarded"

  \* A discard is acted on only once the batch has been enqueued.
  SetsDiscarded(t, isEnqueued, wasDiscarded) ==
    /\ SawDiscard(t) \/ Mutant = "discard_unprompted"
    /\ ~wasDiscarded
    /\ isEnqueued \/ Mutant = "callbacks_while_filling"

  AllDone ==
    IF Mutant = "callbacks_before_jobs" THEN \E j \in AllJobs : job[j] \notin {"queued", "absent"}
                                        ELSE \A j \in AllJobs : job[j] # "queued"

  SetsJobsDone(isEnqueued, wereJobsDone) ==
    /\ Mutant # "no_jobs_finished"
    /\ isEnqueued \/ Mutant = "callbacks_while_filling"
    /\ AllDone /\ (~wereJobsDone \/ Mutant = "enqueue_again")

  \* The callback jobs that this pass enqueues.
  NewCallbacks(t, isEnqueued, wasDiscarded, wereJobsDone) ==
    LET setDiscarded == SetsDiscarded(t, isEnqueued, wasDiscarded)
        setJobsDone  == SetsJobsDone(isEnqueued, wereJobsDone)
    IN (IF setDiscarded /\ OnDiscard /\ Mutant # "no_discard_callback" THEN {"discard"} ELSE {})
       \cup (IF setJobsDone /\ ~(wasDiscarded \/ setDiscarded) /\ OnSuccess THEN {"success"} ELSE {})
       \cup (IF setJobsDone /\ OnFinish THEN {"finish"} ELSE {})

  WithNew(callbacks, new) ==
    [e \in Events |-> IF e \in new THEN IF Deferred THEN "pending" ELSE "queued"
                                   ELSE callbacks[e]]

  \* A callback job that is deferred is on record as owed from the transaction
  \* that decides to enqueue it, so it counts as unfinished at once.
  AnyUnfinished(callbacks) ==
    \E e \in Events : callbacks[e] \in {"queued", "pending"}

  Finishes(jobsDone, callbacks, new) ==
    /\ Mutant # "never_finish"
    /\ jobsDone
    /\ ~AnyUnfinished(callbacks) \/ Mutant = "finish_early"
end define;

\* One pass of _continue_discard_or_finish, on behalf of task t.
macro pass(t, isEnqueued) begin
  with wasDiscarded = discardedAt,
       wereJobsDone = jobsFinishedAt,
       new = NewCallbacks(t, isEnqueued, discardedAt, jobsFinishedAt),
       jobsDone = jobsFinishedAt \/ SetsJobsDone(isEnqueued, jobsFinishedAt),
       callbacks = WithNew(cb, NewCallbacks(t, isEnqueued, discardedAt, jobsFinishedAt)) do
    discardedAt := wasDiscarded \/ SetsDiscarded(t, isEnqueued, wasDiscarded);
    jobsFinishedAt := jobsDone;
    finishedAt := finishedAt \/ Finishes(jobsDone, callbacks, new);
    cb := callbacks;
    enq := [e \in Events |-> IF e \in new THEN enq[e] + 1 ELSE enq[e]];
  end with;
end macro;

\* A job of the batch, and the worker that performs it.
fair process member \in AllJobs
begin
Join:
  \* Batch#add: a late job joins the batch while it runs. Nothing else is touched.
  if self \in LateJobs then
    await job[self] = "absent" /\ exists;
    job[self] := "queued";
    late := IF jobsFinishedAt THEN late \cup {self} ELSE late;
  end if;
Perform:
  \* The end of Job#perform: the job is saved as finished or discarded.
  await job[self] = "queued";
  with outcome \in {"succeeded", "discarded"} do
    job[self] := outcome;
  end with;
  due[self] := TRUE;
Pass:
  \* The perform_unlocked callback: the worker's pass over the batch.
  await due[self];
  due[self] := FALSE;
  if exists then
    pass(self, enqueuedAt);
  end if;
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
        pass(self, enqueuedAt);
      end if;
    end either;
  end while;
end process;

\* Whoever calls Batch#enqueue.
fair process enqueuer = "enqueuer"
begin
Enqueue:
  while TRUE do
    await exists /\ opens < MaxOpens;
    opens := opens + 1;
    if ~enqueuedAt then
      \* A batch that was still being filled: enqueued_at is set, and a pass
      \* is made in the same transaction.
      enqueuedAt := TRUE;
      pass(Sweeper, TRUE);
    else
      \* A batch that was enqueued before. A first transaction clears
      \* discarded_at, jobs_finished_at and finished_at ...
      reopening := TRUE;
      late := {};
      discardedAt := FALSE;
      jobsFinishedAt := FALSE;
      finishedAt := FALSE;
      enq := [e \in Events |-> 0];
Reopened:
      \* ... and a second one makes a pass.
      reopening := FALSE;
      if exists then
        pass(Sweeper, enqueuedAt);
      end if;
    end if;
  end while;
end process;

\* Something keeps making a pass over unfinished batches, so that a pass that
\* was lost with its process is made up for.
fair process sweeper = Sweeper
begin
Sweep:
  while TRUE do
    await exists /\ ~finishedAt;
    pass(Sweeper, enqueuedAt);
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
\* BEGIN TRANSLATION (chksum(pcal) = "b97cd1c1" /\ chksum(tla) = "6a470501")
VARIABLES job, late, enqueuedAt, discardedAt, jobsFinishedAt, finishedAt, 
          exists, opens, reopening, cb, enq, due, missing, kills, pc

(* define statement *)
Members      == AllJobs \ late
JobsDone     == \A j \in Members : job[j] # "queued"
AnyDiscarded == \E j \in Members : job[j] = "discarded"

Outstanding  == {e \in Events : cb[e] \in {"pending", "queued"}}


CallbackOnce == \A e \in Events : enq[e] <= 1


NoCallbacksWhileFilling == opens = 0 => \A e \in Events : enq[e] = 0



JobsFinishedRecorded ==
  /\ jobsFinishedAt => JobsDone
  /\ enq["success"] > 0 \/ enq["finish"] > 0 => jobsFinishedAt
  /\ finishedAt => jobsFinishedAt


EventuallyJobsFinished == <>jobsFinishedAt


CallbacksAfterJobs == enq["success"] > 0 \/ enq["finish"] > 0 => JobsDone


SuccessMeansNoneDiscarded == enq["success"] > 0 => ~AnyDiscarded


DiscardCallbackMeansDiscard == enq["discard"] > 0 => AnyDiscarded


FinishedAfterCallbacks == finishedAt => Outstanding = {}


CallbackFindsBatch == ~missing


EventuallyCallbacks ==
  <>(/\ JobsDone
     /\ OnFinish => enq["finish"] >= 1
     /\ OnDiscard /\ AnyDiscarded => enq["discard"] >= 1
     /\ OnSuccess /\ ~AnyDiscarded => enq["success"] >= 1)


EventuallyFinished == <>finishedAt




TypeOK ==
  /\ job \in [AllJobs -> {"absent", "queued", "succeeded", "discarded"}]
  /\ late \subseteq LateJobs
  /\ enqueuedAt \in BOOLEAN /\ discardedAt \in BOOLEAN
  /\ jobsFinishedAt \in BOOLEAN /\ finishedAt \in BOOLEAN /\ exists \in BOOLEAN
  /\ opens \in 0..MaxOpens /\ reopening \in BOOLEAN
  /\ cb \in [Events -> {"none", "pending", "queued", "done"}]
  /\ enq \in [Events -> Nat]
  /\ due \in [Tasks -> BOOLEAN]
  /\ missing \in BOOLEAN /\ kills \in 0..MaxKills









Counted == IF Mutant # "count_late_jobs" THEN AllJobs \ late ELSE AllJobs



SawDiscard(t) ==
  IF Mutant # "ignore_discards"
    THEN \E j \in Counted : job[j] = "discarded"
    ELSE t \in AllJobs /\ job[t] = "discarded"


SetsDiscarded(t, isEnqueued, wasDiscarded) ==
  /\ SawDiscard(t) \/ Mutant = "discard_unprompted"
  /\ ~wasDiscarded
  /\ isEnqueued \/ Mutant = "callbacks_while_filling"

AllDone ==
  IF Mutant = "callbacks_before_jobs" THEN \E j \in AllJobs : job[j] \notin {"queued", "absent"}
                                      ELSE \A j \in AllJobs : job[j] # "queued"

SetsJobsDone(isEnqueued, wereJobsDone) ==
  /\ Mutant # "no_jobs_finished"
  /\ isEnqueued \/ Mutant = "callbacks_while_filling"
  /\ AllDone /\ (~wereJobsDone \/ Mutant = "enqueue_again")


NewCallbacks(t, isEnqueued, wasDiscarded, wereJobsDone) ==
  LET setDiscarded == SetsDiscarded(t, isEnqueued, wasDiscarded)
      setJobsDone  == SetsJobsDone(isEnqueued, wereJobsDone)
  IN (IF setDiscarded /\ OnDiscard /\ Mutant # "no_discard_callback" THEN {"discard"} ELSE {})
     \cup (IF setJobsDone /\ ~(wasDiscarded \/ setDiscarded) /\ OnSuccess THEN {"success"} ELSE {})
     \cup (IF setJobsDone /\ OnFinish THEN {"finish"} ELSE {})

WithNew(callbacks, new) ==
  [e \in Events |-> IF e \in new THEN IF Deferred THEN "pending" ELSE "queued"
                                 ELSE callbacks[e]]



AnyUnfinished(callbacks) ==
  \E e \in Events : callbacks[e] \in {"queued", "pending"}

Finishes(jobsDone, callbacks, new) ==
  /\ Mutant # "never_finish"
  /\ jobsDone
  /\ ~AnyUnfinished(callbacks) \/ Mutant = "finish_early"


vars == << job, late, enqueuedAt, discardedAt, jobsFinishedAt, finishedAt, 
           exists, opens, reopening, cb, enq, due, missing, kills, pc >>

ProcSet == (AllJobs) \cup (Events) \cup {"enqueuer"} \cup {Sweeper} \cup {"cleanup"} \cup {"trouble"}

Init == (* Global variables *)
        /\ job = [j \in AllJobs |-> IF j \in Jobs THEN "queued" ELSE "absent"]
        /\ late = {}
        /\ enqueuedAt = ~Filling
        /\ discardedAt = FALSE
        /\ jobsFinishedAt = FALSE
        /\ finishedAt = FALSE
        /\ exists = TRUE
        /\ opens = IF Filling THEN 0 ELSE 1
        /\ reopening = FALSE
        /\ cb = [e \in Events |-> "none"]
        /\ enq = [e \in Events |-> 0]
        /\ due = [t \in Tasks |-> FALSE]
        /\ missing = FALSE
        /\ kills = 0
        /\ pc = [self \in ProcSet |-> CASE self \in AllJobs -> "Join"
                                        [] self \in Events -> "Callback"
                                        [] self = "enqueuer" -> "Enqueue"
                                        [] self = Sweeper -> "Sweep"
                                        [] self = "cleanup" -> "Clean"
                                        [] self = "trouble" -> "Trouble"]

Join(self) == /\ pc[self] = "Join"
              /\ IF self \in LateJobs
                    THEN /\ job[self] = "absent" /\ exists
                         /\ job' = [job EXCEPT ![self] = "queued"]
                         /\ late' = (IF jobsFinishedAt THEN late \cup {self} ELSE late)
                    ELSE /\ TRUE
                         /\ UNCHANGED << job, late >>
              /\ pc' = [pc EXCEPT ![self] = "Perform"]
              /\ UNCHANGED << enqueuedAt, discardedAt, jobsFinishedAt, 
                              finishedAt, exists, opens, reopening, cb, enq, 
                              due, missing, kills >>

Perform(self) == /\ pc[self] = "Perform"
                 /\ job[self] = "queued"
                 /\ \E outcome \in {"succeeded", "discarded"}:
                      job' = [job EXCEPT ![self] = outcome]
                 /\ due' = [due EXCEPT ![self] = TRUE]
                 /\ pc' = [pc EXCEPT ![self] = "Pass"]
                 /\ UNCHANGED << late, enqueuedAt, discardedAt, jobsFinishedAt, 
                                 finishedAt, exists, opens, reopening, cb, enq, 
                                 missing, kills >>

Pass(self) == /\ pc[self] = "Pass"
              /\ due[self]
              /\ due' = [due EXCEPT ![self] = FALSE]
              /\ IF exists
                    THEN /\ LET wasDiscarded == discardedAt IN
                              LET wereJobsDone == jobsFinishedAt IN
                                LET new == NewCallbacks(self, enqueuedAt, discardedAt, jobsFinishedAt) IN
                                  LET jobsDone == jobsFinishedAt \/ SetsJobsDone(enqueuedAt, jobsFinishedAt) IN
                                    LET callbacks == WithNew(cb, NewCallbacks(self, enqueuedAt, discardedAt, jobsFinishedAt)) IN
                                      /\ discardedAt' = (wasDiscarded \/ SetsDiscarded(self, enqueuedAt, wasDiscarded))
                                      /\ jobsFinishedAt' = jobsDone
                                      /\ finishedAt' = (finishedAt \/ Finishes(jobsDone, callbacks, new))
                                      /\ cb' = callbacks
                                      /\ enq' = [e \in Events |-> IF e \in new THEN enq[e] + 1 ELSE enq[e]]
                    ELSE /\ TRUE
                         /\ UNCHANGED << discardedAt, jobsFinishedAt, 
                                         finishedAt, cb, enq >>
              /\ pc' = [pc EXCEPT ![self] = "Done"]
              /\ UNCHANGED << job, late, enqueuedAt, exists, opens, reopening, 
                              missing, kills >>

member(self) == Join(self) \/ Perform(self) \/ Pass(self)

Callback(self) == /\ pc[self] = "Callback"
                  /\ \/ /\ cb[self] = "pending"
                        /\ cb' = [cb EXCEPT ![self] = "queued"]
                        /\ UNCHANGED <<discardedAt, jobsFinishedAt, finishedAt, enq, due, missing>>
                     \/ /\ cb[self] = "queued"
                        /\ cb' = [cb EXCEPT ![self] = "done"]
                        /\ due' = [due EXCEPT ![self] = TRUE]
                        /\ missing' = (missing \/ ~exists)
                        /\ UNCHANGED <<discardedAt, jobsFinishedAt, finishedAt, enq>>
                     \/ /\ due[self]
                        /\ due' = [due EXCEPT ![self] = FALSE]
                        /\ IF exists
                              THEN /\ LET wasDiscarded == discardedAt IN
                                        LET wereJobsDone == jobsFinishedAt IN
                                          LET new == NewCallbacks(self, enqueuedAt, discardedAt, jobsFinishedAt) IN
                                            LET jobsDone == jobsFinishedAt \/ SetsJobsDone(enqueuedAt, jobsFinishedAt) IN
                                              LET callbacks == WithNew(cb, NewCallbacks(self, enqueuedAt, discardedAt, jobsFinishedAt)) IN
                                                /\ discardedAt' = (wasDiscarded \/ SetsDiscarded(self, enqueuedAt, wasDiscarded))
                                                /\ jobsFinishedAt' = jobsDone
                                                /\ finishedAt' = (finishedAt \/ Finishes(jobsDone, callbacks, new))
                                                /\ cb' = callbacks
                                                /\ enq' = [e \in Events |-> IF e \in new THEN enq[e] + 1 ELSE enq[e]]
                              ELSE /\ TRUE
                                   /\ UNCHANGED << discardedAt, jobsFinishedAt, 
                                                   finishedAt, cb, enq >>
                        /\ UNCHANGED missing
                  /\ pc' = [pc EXCEPT ![self] = "Callback"]
                  /\ UNCHANGED << job, late, enqueuedAt, exists, opens, 
                                  reopening, kills >>

callback(self) == Callback(self)

Enqueue == /\ pc["enqueuer"] = "Enqueue"
           /\ exists /\ opens < MaxOpens
           /\ opens' = opens + 1
           /\ IF ~enqueuedAt
                 THEN /\ enqueuedAt' = TRUE
                      /\ LET wasDiscarded == discardedAt IN
                           LET wereJobsDone == jobsFinishedAt IN
                             LET new == NewCallbacks(Sweeper, TRUE, discardedAt, jobsFinishedAt) IN
                               LET jobsDone == jobsFinishedAt \/ SetsJobsDone(TRUE, jobsFinishedAt) IN
                                 LET callbacks == WithNew(cb, NewCallbacks(Sweeper, TRUE, discardedAt, jobsFinishedAt)) IN
                                   /\ discardedAt' = (wasDiscarded \/ SetsDiscarded(Sweeper, TRUE, wasDiscarded))
                                   /\ jobsFinishedAt' = jobsDone
                                   /\ finishedAt' = (finishedAt \/ Finishes(jobsDone, callbacks, new))
                                   /\ cb' = callbacks
                                   /\ enq' = [e \in Events |-> IF e \in new THEN enq[e] + 1 ELSE enq[e]]
                      /\ pc' = [pc EXCEPT !["enqueuer"] = "Enqueue"]
                      /\ UNCHANGED << late, reopening >>
                 ELSE /\ reopening' = TRUE
                      /\ late' = {}
                      /\ discardedAt' = FALSE
                      /\ jobsFinishedAt' = FALSE
                      /\ finishedAt' = FALSE
                      /\ enq' = [e \in Events |-> 0]
                      /\ pc' = [pc EXCEPT !["enqueuer"] = "Reopened"]
                      /\ UNCHANGED << enqueuedAt, cb >>
           /\ UNCHANGED << job, exists, due, missing, kills >>

Reopened == /\ pc["enqueuer"] = "Reopened"
            /\ reopening' = FALSE
            /\ IF exists
                  THEN /\ LET wasDiscarded == discardedAt IN
                            LET wereJobsDone == jobsFinishedAt IN
                              LET new == NewCallbacks(Sweeper, enqueuedAt, discardedAt, jobsFinishedAt) IN
                                LET jobsDone == jobsFinishedAt \/ SetsJobsDone(enqueuedAt, jobsFinishedAt) IN
                                  LET callbacks == WithNew(cb, NewCallbacks(Sweeper, enqueuedAt, discardedAt, jobsFinishedAt)) IN
                                    /\ discardedAt' = (wasDiscarded \/ SetsDiscarded(Sweeper, enqueuedAt, wasDiscarded))
                                    /\ jobsFinishedAt' = jobsDone
                                    /\ finishedAt' = (finishedAt \/ Finishes(jobsDone, callbacks, new))
                                    /\ cb' = callbacks
                                    /\ enq' = [e \in Events |-> IF e \in new THEN enq[e] + 1 ELSE enq[e]]
                  ELSE /\ TRUE
                       /\ UNCHANGED << discardedAt, jobsFinishedAt, finishedAt, 
                                       cb, enq >>
            /\ pc' = [pc EXCEPT !["enqueuer"] = "Enqueue"]
            /\ UNCHANGED << job, late, enqueuedAt, exists, opens, due, missing, 
                            kills >>

enqueuer == Enqueue \/ Reopened

Sweep == /\ pc[Sweeper] = "Sweep"
         /\ exists /\ ~finishedAt
         /\ LET wasDiscarded == discardedAt IN
              LET wereJobsDone == jobsFinishedAt IN
                LET new == NewCallbacks(Sweeper, enqueuedAt, discardedAt, jobsFinishedAt) IN
                  LET jobsDone == jobsFinishedAt \/ SetsJobsDone(enqueuedAt, jobsFinishedAt) IN
                    LET callbacks == WithNew(cb, NewCallbacks(Sweeper, enqueuedAt, discardedAt, jobsFinishedAt)) IN
                      /\ discardedAt' = (wasDiscarded \/ SetsDiscarded(Sweeper, enqueuedAt, wasDiscarded))
                      /\ jobsFinishedAt' = jobsDone
                      /\ finishedAt' = (finishedAt \/ Finishes(jobsDone, callbacks, new))
                      /\ cb' = callbacks
                      /\ enq' = [e \in Events |-> IF e \in new THEN enq[e] + 1 ELSE enq[e]]
         /\ pc' = [pc EXCEPT ![Sweeper] = "Sweep"]
         /\ UNCHANGED << job, late, enqueuedAt, exists, opens, reopening, due, 
                         missing, kills >>

sweeper == Sweep

Clean == /\ pc["cleanup"] = "Clean"
         /\ exists /\ finishedAt
         /\ exists' = FALSE
         /\ pc' = [pc EXCEPT !["cleanup"] = "Done"]
         /\ UNCHANGED << job, late, enqueuedAt, discardedAt, jobsFinishedAt, 
                         finishedAt, opens, reopening, cb, enq, due, missing, 
                         kills >>

cleanup == Clean

Trouble == /\ pc["trouble"] = "Trouble"
           /\ kills < MaxKills
           /\ \E t \in Tasks:
                /\ due[t]
                /\ due' = [due EXCEPT ![t] = FALSE]
           /\ kills' = kills + 1
           /\ pc' = [pc EXCEPT !["trouble"] = "Trouble"]
           /\ UNCHANGED << job, late, enqueuedAt, discardedAt, jobsFinishedAt, 
                           finishedAt, exists, opens, reopening, cb, enq, 
                           missing >>

trouble == Trouble

Next == enqueuer \/ sweeper \/ cleanup \/ trouble
           \/ (\E self \in AllJobs: member(self))
           \/ (\E self \in Events: callback(self))

Spec == /\ Init /\ [][Next]_vars
        /\ \A self \in AllJobs : WF_vars(member(self))
        /\ \A self \in Events : WF_vars(callback(self))
        /\ WF_vars(enqueuer)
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
=============================================================================
