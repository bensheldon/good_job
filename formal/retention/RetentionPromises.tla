-------------------------- MODULE RetentionPromises --------------------------
(* What GoodJob promises about deleting old records. Nothing here knows how
   cleanup is written. A design model says what each variable below is. *)
EXTENDS FiniteSets

CONSTANTS Jobs  \* the jobs of one batch

VARIABLES
  jobExists,      \* per job: its row is in the database
  jobFinished,    \* per job: the database says it is finished
  jobOld,         \* per job: it finished longer ago than its retention period
  execExists,     \* per job: it has execution rows
  batchExists,    \* the batch's row is in the database
  batchFinished   \* the database says the batch is finished

obs == <<jobExists, jobFinished, jobOld, execExists, batchExists, batchFinished>>

Deleted(j) == jobExists[j] /\ ~jobExists'[j]

\* An unfinished job is never deleted.
UnfinishedKept == [][\A j \in Jobs : Deleted(j) => jobFinished[j]]_obs

\* A finished job is kept for its retention period.
KeptForRetention == [][\A j \in Jobs : Deleted(j) => jobOld[j]]_obs

\* A job of a batch is not deleted while the batch is unfinished.
BatchJobsKept == [][\A j \in Jobs : Deleted(j) => batchFinished]_obs

\* A batch is deleted only when it is finished.
UnfinishedBatchKept == [][batchExists /\ ~batchExists' => batchFinished]_obs

\* What depends on a row goes first: a batch outlives its jobs,
\* and a job outlives its executions.
BatchOutlivesJobs == \A j \in Jobs : jobExists[j] => batchExists
JobOutlivesExecutions == \A j \in Jobs : execExists[j] => jobExists[j]
=============================================================================
