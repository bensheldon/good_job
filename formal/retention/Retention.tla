----------------------------- MODULE Retention -----------------------------
(* A design: GoodJob.cleanup_preserved_jobs deleting the jobs of one batch,
   their executions and the batch, while jobs finish, time passes, and
   someone retries a finished job from the dashboard. README.md maps each
   action to its Ruby method. The promises are in RetentionIdeal.tla. *)
EXTENDS Naturals, FiniteSets

CONSTANTS
  Jobs,
  MaxRetries,  \* how many times a finished job may be retried by hand
  Design,      \* "today" or "candidate"
  Mutant

VARIABLES
  exists, finished, old, execs,   \* per job
  bExists, bFinished, bOld,       \* the batch
  pc, picked,                     \* the cleanup: where it is, and the ids it plucked
  retries

vars == <<exists, finished, old, execs, bExists, bFinished, bOld, pc, picked, retries>>
jobv == <<exists, finished, old, execs>>
batv == <<bExists, bFinished, bOld>>

Init ==
  /\ exists = [j \in Jobs |-> TRUE]
  /\ finished = [j \in Jobs |-> FALSE]
  /\ old = [j \in Jobs |-> FALSE]
  /\ execs = [j \in Jobs |-> FALSE]
  /\ bExists = TRUE /\ bFinished = FALSE /\ bOld = FALSE
  /\ pc = "idle" /\ picked = {} /\ retries = 0

\* Job#perform: the job runs, leaves an execution, and is finished.
Finish(j) ==
  /\ exists[j] /\ ~finished[j]
  /\ finished' = [finished EXCEPT ![j] = TRUE]
  /\ execs' = [execs EXCEPT ![j] = TRUE]
  /\ UNCHANGED <<exists, old, batv, pc, picked, retries>>

\* The batch finishes once every job it has is finished.
FinishBatch ==
  /\ bExists /\ ~bFinished
  /\ \A j \in Jobs : exists[j] => finished[j]
  /\ bFinished' = TRUE
  /\ UNCHANGED <<jobv, bExists, bOld, pc, picked, retries>>

\* The retention period of a finished job, or of the batch, passes. A batch
\* finishes after its jobs, so it is not old before they are.
Age(j) ==
  /\ exists[j] /\ finished[j] /\ ~old[j]
  /\ old' = [old EXCEPT ![j] = TRUE]
  /\ UNCHANGED <<exists, finished, execs, batv, pc, picked, retries>>

AgeBatch ==
  /\ bExists /\ bFinished /\ ~bOld
  /\ \A j \in Jobs : exists[j] /\ finished[j] => old[j]
  /\ bOld' = TRUE
  /\ UNCHANGED <<jobv, bExists, bFinished, pc, picked, retries>>

\* Job#retry_job from the dashboard: a finished job is unfinished again.
\* It does not touch the batch.
Retry(j) ==
  /\ exists[j] /\ finished[j] /\ retries < MaxRetries
  /\ finished' = [finished EXCEPT ![j] = FALSE]
  /\ old' = [old EXCEPT ![j] = FALSE]
  /\ retries' = retries + 1
  /\ UNCHANGED <<exists, execs, batv, pc, picked>>

\* --- cleanup_preserved_jobs ---

Deletable(j) ==
  /\ exists[j]
  /\ \/ Mutant = "delete_unfinished"
     \/ /\ finished[j]
        /\ old[j] \/ Mutant = "ignore_retention"
        /\ Design = "candidate" /\ Mutant # "ignore_batch" => bFinished

\* One run of cleanup deletes jobs until none is left to delete, and only then
\* looks at batches.
Start ==
  /\ pc = "idle" /\ pc' = "pluck"
  /\ UNCHANGED <<jobv, batv, picked, retries>>

\* jobs_query.pluck(:active_job_id): the finished jobs that are old enough.
\* Today the query does not look at the batch.
Pluck ==
  /\ pc = "pluck"
  /\ picked' = {j \in Jobs : Deletable(j)}
  /\ pc' = IF picked' = {} THEN "batches" ELSE "executions"
  /\ UNCHANGED <<jobv, batv, retries>>

\* Execution.where(active_job_id: ids).delete_all, then
\* Job.where(active_job_id: ids).delete_all: two statements. Today neither
\* looks at the job again. The candidate deletes only what is still deletable,
\* executions and job together.
DeleteExecutions ==
  /\ pc = "executions"
  /\ pc' = "jobs"
  /\ IF Design = "candidate"
       THEN UNCHANGED execs
       ELSE execs' = [j \in Jobs |-> execs[j] /\ j \notin picked]
  /\ UNCHANGED <<exists, finished, old, batv, picked, retries>>

DeleteJobs ==
  /\ pc = "jobs"
  /\ pc' = "pluck" /\ picked' = {}
  /\ LET gone == IF Design = "candidate" THEN {j \in picked : Deletable(j)} ELSE picked
     IN /\ exists' = [j \in Jobs |-> exists[j] /\ j \notin gone]
        /\ execs' = [j \in Jobs |-> execs[j] /\ (j \notin gone \/ Mutant = "jobs_before_executions")]
  /\ UNCHANGED <<finished, old, batv, retries>>

\* batches_query.delete_all: finished batches that are old enough. Today it
\* does not look at the batch's jobs.
DeleteBatch ==
  /\ pc = "batches" /\ pc' = "idle"
  /\ LET delete == /\ bExists
                   /\ \/ Mutant = "delete_unfinished_batch"
                      \/ /\ bFinished
                         /\ bOld \/ Mutant = "batch_first"
                         /\ Design = "candidate" /\ Mutant # "batch_first" => \A j \in Jobs : ~exists[j]
     IN bExists' = (bExists /\ ~delete)
  /\ UNCHANGED <<jobv, bFinished, bOld, picked, retries>>

Next == \/ \E j \in Jobs : Finish(j) \/ Age(j) \/ Retry(j)
        \/ FinishBatch \/ AgeBatch
        \/ Start \/ Pluck \/ DeleteExecutions \/ DeleteJobs \/ DeleteBatch
Spec == Init /\ [][Next]_vars

\* --- the promises, in this design's terms ---

Ideal == INSTANCE RetentionIdeal WITH
  jobExists <- exists, jobFinished <- finished, jobOld <- old, execExists <- execs,
  batchExists <- bExists, batchFinished <- bFinished

UnfinishedKept        == Ideal!UnfinishedKept
KeptForRetention      == Ideal!KeptForRetention
BatchJobsKept         == Ideal!BatchJobsKept
UnfinishedBatchKept   == Ideal!UnfinishedBatchKept
BatchOutlivesJobs     == Ideal!BatchOutlivesJobs
JobOutlivesExecutions == Ideal!JobOutlivesExecutions

\* --- states that must be reachable, each stated as its denial ---

NeverJobDeleted   == \A j \in Jobs : exists[j]
NeverBatchDeleted == bExists
NeverAllDeleted   == bExists \/ \E j \in Jobs : exists[j]
=============================================================================
