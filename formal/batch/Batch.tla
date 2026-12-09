------------------------------- MODULE Batch -------------------------------
(* A design: one batch whose jobs finish or are discarded in several
   threads. Each thread then runs BatchRecord#_continue_discard_or_finish,
   the callback jobs are enqueued and performed, and cleanup deletes a
   finished batch. README.md maps each action to its Ruby method. The
   promises it is checked against are in BatchIdeal.tla. *)
EXTENDS Naturals, FiniteSets

CONSTANTS
  Jobs,
  LateJobs,  \* jobs that are added to the batch with `add` while it runs
  Filling,   \* the batch starts out not enqueued yet, still being filled
  MaxOpens,  \* how many times the batch may be enqueued
  OnDiscard, OnSuccess, OnFinish,  \* which callbacks the batch has
  Deferred,  \* the callback job classes enqueue after the transaction commits
  MaxKills,  \* how many times a process may be killed between two of its steps
  Design,    \* "main"; "pr1937"; or "candidate": see README.md
  Mutant     \* "none", or a deliberate break that some promise must catch

Events == {"discard", "success", "finish"}
AllJobs == Jobs \cup LateJobs
Tasks  == AllJobs \cup Events  \* each job, and each callback job, owes the batch one pass
Sweeper == "sweeper"

VARIABLES
  job,           \* per job: "absent", "queued", "succeeded" or "discarded"
  late,          \* the jobs added after jobs_finished_at was set
  enqueuedAt,    \* good_job_batches.enqueued_at is set
  opens,         \* how many times the batch was enqueued
  reopening,     \* an enqueue of an existing batch is between its two transactions
  cb,            \* per callback job: "none", "pending" (deferred, not inserted), "queued", "done", "lost"
  due,           \* per task: its pass of _continue_discard_or_finish is still to run
  discardedAt, jobsFinishedAt, finishedAt,  \* good_job_batches columns
  exists,        \* the batch row
  enq,           \* per callback: how many times it was enqueued since the batch was last opened
  missing,       \* a callback job ran after its batch was deleted
  kills

vars == <<job, late, enqueuedAt, opens, reopening, cb, due, discardedAt, jobsFinishedAt,
          finishedAt, exists, enq, missing, kills>>
chg  == <<late, enqueuedAt, opens, reopening>>

Init ==
  /\ job = [j \in AllJobs |-> IF j \in Jobs THEN "queued" ELSE "absent"]
  /\ late = {}
  /\ enqueuedAt = ~Filling
  /\ opens = (IF Filling THEN 0 ELSE 1)
  /\ reopening = FALSE
  /\ cb = [e \in Events |-> "none"]
  /\ due = [t \in Tasks |-> FALSE]
  /\ discardedAt = FALSE /\ jobsFinishedAt = FALSE /\ finishedAt = FALSE
  /\ exists = TRUE
  /\ enq = [e \in Events |-> 0]
  /\ missing = FALSE /\ kills = 0

\* Job#perform saves the job as finished; its pass over the batch comes later,
\* in the perform_unlocked callback.
Finish(j) ==
  /\ job[j] = "queued"
  /\ \E outcome \in {"succeeded", "discarded"} : job' = [job EXCEPT ![j] = outcome]
  /\ due' = [due EXCEPT ![j] = TRUE]
  /\ UNCHANGED <<chg, cb, discardedAt, jobsFinishedAt, finishedAt, exists, enq, missing, kills>>

\* The body of _continue_discard_or_finish: one transaction under the batch's
\* advisory lock, on behalf of task t. It is given the columns as it finds
\* them, because an enqueue changes them in the same transaction.
Body(t, isEnqueued, wasDiscarded, wereJobsDone, wasFinished) ==
  LET counted == IF Design = "candidate" /\ Mutant # "count_late_jobs" THEN AllJobs \ late ELSE AllJobs
      sawDiscard == IF Design = "candidate" /\ Mutant # "ignore_discards"
                      THEN \E j \in counted : job[j] = "discarded"
                      ELSE t \in AllJobs /\ job[t] = "discarded"
      \* Today a discard is acted on whether or not the batch has been enqueued.
      mayDiscard == Design # "candidate" \/ isEnqueued \/ Mutant = "callbacks_while_filling"
      setDiscarded == (sawDiscard \/ Mutant = "discard_unprompted") /\ ~wasDiscarded /\ mayDiscard
      discarded    == wasDiscarded \/ setDiscarded
      allDone      == IF Mutant = "callbacks_before_jobs" THEN \E j \in AllJobs : job[j] \notin {"queued", "absent"}
                                                         ELSE \A j \in AllJobs : job[j] # "queued"
      setJobsDone  == /\ Mutant # "no_jobs_finished"
                      /\ isEnqueued \/ Mutant = "callbacks_while_filling"
                      /\ allDone /\ (~wereJobsDone \/ Mutant = "enqueue_again")
      new == (IF setDiscarded /\ OnDiscard /\ Mutant # "no_discard_callback" THEN {"discard"} ELSE {})
             \cup (IF setJobsDone /\ ~discarded /\ OnSuccess THEN {"success"} ELSE {})
             \cup (IF setJobsDone /\ OnFinish THEN {"finish"} ELSE {})
      cb2 == [e \in Events |-> IF e \in new
                                 THEN IF Deferred THEN "pending" ELSE "queued"
                                 ELSE cb[e]]
      \* callback_jobs.where(finished_at: nil): today a deferred job is not a row yet;
      \* the candidate records that it is owed in the same transaction
      unfinished == \E e \in Events : \/ cb2[e] = "queued"
                                      \/ Design = "candidate" /\ cb2[e] = "pending"
      jobsDone2 == wereJobsDone \/ setJobsDone
  IN /\ discardedAt' = discarded
     /\ jobsFinishedAt' = jobsDone2
     /\ cb' = cb2
     /\ enq' = [e \in Events |-> IF e \in new THEN enq[e] + 1 ELSE enq[e]]
     /\ finishedAt' = \/ wasFinished
                      \/ /\ Mutant # "never_finish"
                         /\ jobsDone2
                         /\ ~unfinished \/ Mutant = "finish_early"
                         /\ Design = "pr1937" => new = {}

Now(t) == Body(t, enqueuedAt, discardedAt, jobsFinishedAt, finishedAt)

Pass(t) ==
  /\ due[t]
  /\ due' = [due EXCEPT ![t] = FALSE]
  /\ IF exists THEN Now(t)
               ELSE UNCHANGED <<cb, discardedAt, jobsFinishedAt, finishedAt, enq>>
  /\ UNCHANGED <<chg, job, exists, missing, kills>>

\* The process is killed after its job was saved and before its pass.
LosePass(t) ==
  /\ due[t] /\ kills < MaxKills
  /\ due' = [due EXCEPT ![t] = FALSE]
  /\ kills' = kills + 1
  /\ UNCHANGED <<chg, job, cb, discardedAt, jobsFinishedAt, finishedAt, exists, enq, missing>>

\* after_all_transactions_commit: the callback job is inserted.
Insert(e) ==
  /\ cb[e] = "pending"
  /\ cb' = [cb EXCEPT ![e] = "queued"]
  /\ UNCHANGED <<chg, job, due, discardedAt, jobsFinishedAt, finishedAt, exists, enq, missing, kills>>

\* The process is killed after the commit and before the insert. Today the
\* callback job existed only in memory. The candidate has it on record.
LoseInsert(e) ==
  /\ Design # "candidate" /\ cb[e] = "pending" /\ kills < MaxKills
  /\ cb' = [cb EXCEPT ![e] = "lost"]
  /\ kills' = kills + 1
  /\ UNCHANGED <<chg, job, due, discardedAt, jobsFinishedAt, finishedAt, exists, enq, missing>>

\* A worker performs the callback job, which deserializes its batch.
Perform(e) ==
  /\ cb[e] = "queued"
  /\ cb' = [cb EXCEPT ![e] = "done"]
  /\ due' = [due EXCEPT ![e] = TRUE]
  /\ missing' = (missing \/ ~exists)
  /\ UNCHANGED <<chg, job, discardedAt, jobsFinishedAt, finishedAt, exists, enq, kills>>

\* GoodJob.cleanup_preserved_jobs
Cleanup ==
  /\ exists /\ finishedAt
  /\ exists' = FALSE
  /\ UNCHANGED <<chg, job, cb, due, discardedAt, jobsFinishedAt, finishedAt, enq, missing, kills>>

\* Candidate only: something keeps making a pass over unfinished batches,
\* so that a pass lost with its process is made up for.
Sweep ==
  /\ Design = "candidate" /\ exists /\ ~finishedAt
  /\ Now(Sweeper)
  /\ UNCHANGED <<chg, job, due, exists, missing, kills>>

\* Batch#add: a job joins the batch while it runs. Nothing else is touched.
Add(j) ==
  /\ j \in LateJobs /\ job[j] = "absent" /\ exists
  /\ job' = [job EXCEPT ![j] = "queued"]
  /\ late' = IF jobsFinishedAt THEN late \cup {j} ELSE late
  /\ UNCHANGED <<enqueuedAt, opens, reopening, cb, due, discardedAt, jobsFinishedAt,
                 finishedAt, exists, enq, missing, kills>>

\* Batch#enqueue on a batch that is still being filled: enqueued_at is set,
\* and a pass is made in the same transaction.
Open ==
  /\ exists /\ ~enqueuedAt /\ opens < MaxOpens
  /\ enqueuedAt' = TRUE /\ opens' = opens + 1
  /\ Body(Sweeper, TRUE, discardedAt, jobsFinishedAt, finishedAt)
  /\ UNCHANGED <<job, late, reopening, due, exists, missing, kills>>

\* Batch#enqueue on a batch that was enqueued before. A first transaction
\* clears discarded_at, jobs_finished_at and finished_at ...
Reopen ==
  /\ exists /\ enqueuedAt /\ ~reopening /\ opens < MaxOpens
  /\ reopening' = TRUE /\ opens' = opens + 1 /\ late' = {}
  /\ discardedAt' = FALSE /\ jobsFinishedAt' = FALSE /\ finishedAt' = FALSE
  /\ enq' = [e \in Events |-> 0]
  /\ UNCHANGED <<job, enqueuedAt, cb, due, exists, missing, kills>>

\* ... and a second one sets enqueued_at again and makes a pass.
Reopened ==
  /\ reopening /\ reopening' = FALSE
  /\ IF exists THEN Now(Sweeper)
               ELSE UNCHANGED <<cb, discardedAt, jobsFinishedAt, finishedAt, enq>>
  /\ UNCHANGED <<job, late, enqueuedAt, opens, due, exists, missing, kills>>

Work == \/ \E j \in AllJobs : Finish(j) \/ Add(j)
        \/ Open \/ Reopen \/ Reopened
        \/ \E t \in Tasks : Pass(t)
        \/ \E e \in Events : Insert(e) \/ Perform(e)
        \/ Sweep

Next == \/ Work \/ Cleanup
        \/ \E t \in Tasks : LosePass(t)
        \/ \E e \in Events : LoseInsert(e)
Spec == Init /\ [][Next]_vars
FairSpec == Spec /\ WF_vars(Work) /\ WF_vars(Sweep)

\* --- the promises, in this design's terms ---

Ideal == INSTANCE BatchIdeal WITH
  outcome     <- job,
  Jobs        <- AllJobs,
  enqueued    <- enq,
  outstanding <- {e \in Events : cb[e] \in {"pending", "queued"}},
  jobsFinished <- jobsFinishedAt,
  finished    <- finishedAt

CallbackOnce              == Ideal!CallbackOnce
NoCallbacksWhileFilling   == Ideal!NoCallbacksWhileFilling
JobsFinishedRecorded      == Ideal!JobsFinishedRecorded
EventuallyJobsFinished    == Ideal!EventuallyJobsFinished
CallbacksAfterJobs        == Ideal!CallbacksAfterJobs
SuccessMeansNoneDiscarded == Ideal!SuccessMeansNoneDiscarded
DiscardCallbackMeansDiscard == Ideal!DiscardCallbackMeansDiscard
FinishedAfterCallbacks    == Ideal!FinishedAfterCallbacks
CallbackFindsBatch        == Ideal!CallbackFindsBatch
EventuallyCallbacks       == Ideal!EventuallyCallbacks
EventuallyFinished        == Ideal!EventuallyFinished

\* --- states that must be reachable, each stated as its denial ---

NeverReopened        == opens <= 1
NeverLate            == late = {}
NeverFinished        == ~finishedAt
NeverDeleted         == exists
NeverDiscardCallback == enq["discard"] = 0
NeverSuccessCallback == enq["success"] = 0
NeverCallbackRan     == \A e \in Events : cb[e] # "done"
=============================================================================
