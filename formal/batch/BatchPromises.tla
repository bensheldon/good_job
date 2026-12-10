---------------------------- MODULE BatchPromises ----------------------------
(* What GoodJob promises about one batch. Nothing here knows how a batch is
   locked or when its callback jobs are inserted. A design model says what
   each variable below is in its own terms. *)
EXTENDS Naturals, FiniteSets

CONSTANTS Jobs, OnDiscard, OnSuccess, OnFinish

VARIABLES
  outcome,      \* per job: "absent" (not added yet), "queued", "succeeded" or "discarded"
  late,         \* the jobs that were added after the batch said its jobs had finished
  opens,        \* how many times the batch was opened, by enqueue
  enqueued,     \* per callback ("discard", "success", "finish"): how many times it was
                \*   enqueued since the batch was last opened
  outstanding,  \* the callbacks that are owed or enqueued, and have not completed
  jobsFinished, \* the database says the batch's jobs have all finished
  finished,     \* the database says the batch is finished
  missing       \* a callback job ran and its batch was gone

\* A job that is added after the batch said its jobs had finished changes
\* nothing, so the promises are about the other jobs.
Members      == Jobs \ late
JobsDone     == \A j \in Members : outcome[j] # "queued"
AnyDiscarded == \E j \in Members : outcome[j] = "discarded"

\* Each callback is enqueued at most once for each time the batch is opened.
CallbackOnce == \A e \in DOMAIN enqueued : enqueued[e] <= 1

\* A batch that is still being filled runs no callbacks.
NoCallbacksWhileFilling == opens = 0 => \A e \in DOMAIN enqueued : enqueued[e] = 0

\* The batch says its jobs have finished only when they all have. on_success
\* and on_finish are enqueued only once it says so, and it is finished only after.
JobsFinishedRecorded ==
  /\ jobsFinished => JobsDone
  /\ enqueued["success"] > 0 \/ enqueued["finish"] > 0 => jobsFinished
  /\ finished => jobsFinished

\* The batch says its jobs have finished in the end, once they have.
EventuallyJobsFinished == <>jobsFinished

\* on_success and on_finish wait for every job.
CallbacksAfterJobs == enqueued["success"] > 0 \/ enqueued["finish"] > 0 => JobsDone

\* on_success means that no job was discarded.
SuccessMeansNoneDiscarded == enqueued["success"] > 0 => ~AnyDiscarded

\* on_discard means that a job was discarded.
DiscardCallbackMeansDiscard == enqueued["discard"] > 0 => AnyDiscarded

\* A batch is finished only once its jobs have finished (JobsFinishedRecorded)
\* and its callback jobs have completed.
FinishedAfterCallbacks == finished => outstanding = {}

\* A callback job finds its batch.
CallbackFindsBatch == ~missing

\* The callbacks that are due are enqueued in the end.
EventuallyCallbacks ==
  <>(/\ JobsDone
     /\ OnFinish => enqueued["finish"] >= 1
     /\ OnDiscard /\ AnyDiscarded => enqueued["discard"] >= 1
     /\ OnSuccess /\ ~AnyDiscarded => enqueued["success"] >= 1)

\* A batch whose jobs all finish is finished in the end.
EventuallyFinished == <>finished
=============================================================================
