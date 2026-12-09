------------------------------ MODULE JobIdeal ------------------------------
(* What GoodJob promises about one job. Nothing here knows how a job is
   claimed: no advisory locks, no process records, no lock strategies. A
   design model says what each variable below is in its own terms, and TLC
   checks that every behaviour of the design keeps these promises.

   The promise under faults is at-least-once: a worker that lost its
   connection or stalled may still be running the job when another starts
   it, but it can no longer change the job. The database is the source of
   truth for who has the job. What it must not do is hide that this
   happened: every run leaves its own execution record, and a run that
   completed is recorded as completed even when its worker had lost the job. *)
EXTENDS Naturals, FiniteSets

VARIABLES
  finished,    \* the database says the job is finished
  requeues,    \* how many times the database has put the job back to run again
  owner,       \* the worker the database names as performing the job, or the model's None
  performing,  \* the workers running the job's code
  faulted,     \* of those, the ones that lost a connection or stalled since they claimed
  stopped,     \* the workers whose process stopped in an orderly way
  started,            \* the runs of the job's code that began
  completed,          \* the runs that reached their end
  recorded,           \* the runs that have an execution record
  recordedCompleted   \* the runs whose execution record says they completed

obs == <<finished, requeues, owner, performing, faulted, stopped,
         started, completed, recorded, recordedCompleted>>

\* Without a fault, a job is performed by one worker at a time.
OnePerformer == Cardinality(performing \ faulted) <= 1

\* The database names the worker that is performing the job.
OwnerNamed == \A w \in performing \ faulted : owner = w

\* Only the worker the database names can finish the job or put it back.
Fenced == [][finished' # finished \/ requeues' # requeues
               => \E w \in performing \ performing' : owner = w]_obs

\* A finished job stays finished, and nobody starts performing it.
FinishedIsFinal == [][finished => finished' /\ performing' \subseteq performing]_obs

\* A process that stops in an orderly way leaves no job owned.
StoppedOwnsNothing == owner \notin stopped

\* Every run of the job's code has an execution record, and only runs have one.
RunsRecorded == recorded = started

\* An execution record says a run completed exactly when it did, whoever has
\* the job by then. Two overlapping runs are then two records that show it.
CompletionsRecorded == recordedCompleted = completed

\* A job is finished in the end, once faults stop and while a worker survives.
EventuallyFinished == <>finished
=============================================================================
