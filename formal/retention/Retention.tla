----------------------------- MODULE Retention -----------------------------
(* A design: GoodJob.cleanup_preserved_jobs deleting the jobs of one batch,
   their executions and the batch, while jobs finish, time passes, and
   someone retries a finished job from the dashboard. Written in PlusCal.
   README.md maps each step to its Ruby method. The promises are in
   RetentionIdeal.tla. *)
EXTENDS Naturals, FiniteSets

CONSTANTS
  Jobs,
  MaxRetries,  \* how many times a finished job may be retried by hand
  Design,      \* "today" or "candidate"
  Mutant

(* --algorithm Retention

variables
  \* each job: its row exists, it is finished, its retention period has passed,
  \* and it has executions
  exists   = [j \in Jobs |-> TRUE],
  finished = [j \in Jobs |-> FALSE],
  old      = [j \in Jobs |-> FALSE],
  execs    = [j \in Jobs |-> FALSE],
  \* the batch
  bExists = TRUE, bFinished = FALSE, bOld = FALSE,
  \* the ids that cleanup plucked
  picked = {},
  retries = 0;

define
  \* May cleanup delete this job? Today the query does not look at the batch.
  Deletable(j) ==
    /\ exists[j]
    /\ \/ Mutant = "delete_unfinished"
       \/ /\ finished[j]
          /\ old[j] \/ Mutant = "ignore_retention"
          /\ Design = "candidate" /\ Mutant # "ignore_batch" => bFinished

  \* May cleanup delete the batch? Today the query does not look at its jobs.
  BatchDeletable ==
    /\ bExists
    /\ \/ Mutant = "delete_unfinished_batch"
       \/ /\ bFinished
          /\ bOld \/ Mutant = "batch_first"
          /\ Design = "candidate" /\ Mutant # "batch_first" => \A j \in Jobs : ~exists[j]
end define;

\* A worker performs the job: it leaves an execution and is finished.
\* It can run again after someone retries it.
process job \in Jobs
begin
Perform:
  while TRUE do
    await exists[self] /\ ~finished[self];
    finished[self] := TRUE;
    execs[self] := TRUE;
  end while;
end process;

\* The batch finishes once every job that it has is finished.
process batch = "batch"
begin
FinishBatch:
  await bExists /\ ~bFinished;
  await \A j \in Jobs : exists[j] => finished[j];
  bFinished := TRUE;
end process;

\* Time passes: the retention period of a finished job, or of the batch, runs
\* out. A batch finishes after its jobs, so it is not old before they are.
process time = "time"
begin
Age:
  while TRUE do
    either
      with j \in Jobs do
        await exists[j] /\ finished[j] /\ ~old[j];
        old[j] := TRUE;
      end with;
    or
      await bExists /\ bFinished /\ ~bOld;
      await \A j \in Jobs : exists[j] /\ finished[j] => old[j];
      bOld := TRUE;
    end either;
  end while;
end process;

\* Job#retry_job from the dashboard: a finished job is unfinished again.
\* It does not touch the batch.
process dashboard = "dashboard"
begin
Retry:
  while TRUE do
    with j \in Jobs do
      await exists[j] /\ finished[j] /\ retries < MaxRetries;
      finished[j] := FALSE;
      old[j] := FALSE;
      retries := retries + 1;
    end with;
  end while;
end process;

\* GoodJob.cleanup_preserved_jobs. One run deletes jobs until none is left to
\* delete, and only then looks at batches.
process cleanup = "cleanup"
begin
Pluck:
  \* jobs_query.pluck(:active_job_id)
  picked := {j \in Jobs : Deletable(j)};
  if picked = {} then
    goto DeleteBatch;
  end if;
DeleteExecutions:
  \* Execution.where(active_job_id: ids).delete_all. Today it does not look at
  \* the jobs again. The candidate deletes executions together with their job.
  if Design # "candidate" then
    execs := [j \in Jobs |-> execs[j] /\ j \notin picked];
  end if;
DeleteJobs:
  \* Job.where(active_job_id: ids).delete_all. Today it deletes by id alone.
  \* The candidate deletes only the jobs that are still deletable.
  with gone = IF Design = "candidate" THEN {j \in picked : Deletable(j)} ELSE picked do
    exists := [j \in Jobs |-> exists[j] /\ j \notin gone];
    execs := [j \in Jobs |-> execs[j] /\ (j \notin gone \/ Mutant = "jobs_before_executions")];
  end with;
  picked := {};
  goto Pluck;
DeleteBatch:
  \* batches_query.delete_all
  bExists := bExists /\ ~BatchDeletable;
  goto Pluck;
end process;

end algorithm; *)
\* BEGIN TRANSLATION (chksum(pcal) = "e87000f1" /\ chksum(tla) = "c43a081e")
VARIABLES exists, finished, old, execs, bExists, bFinished, bOld, picked, 
          retries, pc

(* define statement *)
Deletable(j) ==
  /\ exists[j]
  /\ \/ Mutant = "delete_unfinished"
     \/ /\ finished[j]
        /\ old[j] \/ Mutant = "ignore_retention"
        /\ Design = "candidate" /\ Mutant # "ignore_batch" => bFinished


BatchDeletable ==
  /\ bExists
  /\ \/ Mutant = "delete_unfinished_batch"
     \/ /\ bFinished
        /\ bOld \/ Mutant = "batch_first"
        /\ Design = "candidate" /\ Mutant # "batch_first" => \A j \in Jobs : ~exists[j]


vars == << exists, finished, old, execs, bExists, bFinished, bOld, picked, 
           retries, pc >>

ProcSet == (Jobs) \cup {"batch"} \cup {"time"} \cup {"dashboard"} \cup {"cleanup"}

Init == (* Global variables *)
        /\ exists = [j \in Jobs |-> TRUE]
        /\ finished = [j \in Jobs |-> FALSE]
        /\ old = [j \in Jobs |-> FALSE]
        /\ execs = [j \in Jobs |-> FALSE]
        /\ bExists = TRUE
        /\ bFinished = FALSE
        /\ bOld = FALSE
        /\ picked = {}
        /\ retries = 0
        /\ pc = [self \in ProcSet |-> CASE self \in Jobs -> "Perform"
                                        [] self = "batch" -> "FinishBatch"
                                        [] self = "time" -> "Age"
                                        [] self = "dashboard" -> "Retry"
                                        [] self = "cleanup" -> "Pluck"]

Perform(self) == /\ pc[self] = "Perform"
                 /\ exists[self] /\ ~finished[self]
                 /\ finished' = [finished EXCEPT ![self] = TRUE]
                 /\ execs' = [execs EXCEPT ![self] = TRUE]
                 /\ pc' = [pc EXCEPT ![self] = "Perform"]
                 /\ UNCHANGED << exists, old, bExists, bFinished, bOld, picked, 
                                 retries >>

job(self) == Perform(self)

FinishBatch == /\ pc["batch"] = "FinishBatch"
               /\ bExists /\ ~bFinished
               /\ \A j \in Jobs : exists[j] => finished[j]
               /\ bFinished' = TRUE
               /\ pc' = [pc EXCEPT !["batch"] = "Done"]
               /\ UNCHANGED << exists, finished, old, execs, bExists, bOld, 
                               picked, retries >>

batch == FinishBatch

Age == /\ pc["time"] = "Age"
       /\ \/ /\ \E j \in Jobs:
                  /\ exists[j] /\ finished[j] /\ ~old[j]
                  /\ old' = [old EXCEPT ![j] = TRUE]
             /\ bOld' = bOld
          \/ /\ bExists /\ bFinished /\ ~bOld
             /\ \A j \in Jobs : exists[j] /\ finished[j] => old[j]
             /\ bOld' = TRUE
             /\ old' = old
       /\ pc' = [pc EXCEPT !["time"] = "Age"]
       /\ UNCHANGED << exists, finished, execs, bExists, bFinished, picked, 
                       retries >>

time == Age

Retry == /\ pc["dashboard"] = "Retry"
         /\ \E j \in Jobs:
              /\ exists[j] /\ finished[j] /\ retries < MaxRetries
              /\ finished' = [finished EXCEPT ![j] = FALSE]
              /\ old' = [old EXCEPT ![j] = FALSE]
              /\ retries' = retries + 1
         /\ pc' = [pc EXCEPT !["dashboard"] = "Retry"]
         /\ UNCHANGED << exists, execs, bExists, bFinished, bOld, picked >>

dashboard == Retry

Pluck == /\ pc["cleanup"] = "Pluck"
         /\ picked' = {j \in Jobs : Deletable(j)}
         /\ IF picked' = {}
               THEN /\ pc' = [pc EXCEPT !["cleanup"] = "DeleteBatch"]
               ELSE /\ pc' = [pc EXCEPT !["cleanup"] = "DeleteExecutions"]
         /\ UNCHANGED << exists, finished, old, execs, bExists, bFinished, 
                         bOld, retries >>

DeleteExecutions == /\ pc["cleanup"] = "DeleteExecutions"
                    /\ IF Design # "candidate"
                          THEN /\ execs' = [j \in Jobs |-> execs[j] /\ j \notin picked]
                          ELSE /\ TRUE
                               /\ execs' = execs
                    /\ pc' = [pc EXCEPT !["cleanup"] = "DeleteJobs"]
                    /\ UNCHANGED << exists, finished, old, bExists, bFinished, 
                                    bOld, picked, retries >>

DeleteJobs == /\ pc["cleanup"] = "DeleteJobs"
              /\ LET gone == IF Design = "candidate" THEN {j \in picked : Deletable(j)} ELSE picked IN
                   /\ exists' = [j \in Jobs |-> exists[j] /\ j \notin gone]
                   /\ execs' = [j \in Jobs |-> execs[j] /\ (j \notin gone \/ Mutant = "jobs_before_executions")]
              /\ picked' = {}
              /\ pc' = [pc EXCEPT !["cleanup"] = "Pluck"]
              /\ UNCHANGED << finished, old, bExists, bFinished, bOld, retries >>

DeleteBatch == /\ pc["cleanup"] = "DeleteBatch"
               /\ bExists' = (bExists /\ ~BatchDeletable)
               /\ pc' = [pc EXCEPT !["cleanup"] = "Pluck"]
               /\ UNCHANGED << exists, finished, old, execs, bFinished, bOld, 
                               picked, retries >>

cleanup == Pluck \/ DeleteExecutions \/ DeleteJobs \/ DeleteBatch

Next == batch \/ time \/ dashboard \/ cleanup
           \/ (\E self \in Jobs: job(self))

Spec == Init /\ [][Next]_vars

\* END TRANSLATION 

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
