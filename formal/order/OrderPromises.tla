---------------------------- MODULE OrderPromises ----------------------------
(* What GoodJob promises about which job a worker takes, and when. Nothing
   here knows how the dequeue query is written. Order is promised for one
   worker each time it looks, not across workers. *)
EXTENDS Naturals

CONSTANTS Jobs, Workers, None,
          Works(_, _)   \* Works(w, q): worker w is assigned to queue q

VARIABLES
  now,        \* the time
  priority,   \* per job: smaller goes first
  schedule,   \* per job: its scheduled_at, which changes when the job is put back
  queue,      \* per job
  paused,     \* the queues that are paused
  owner,      \* per job: the worker that has taken it, or None
  finished    \* per job

obs == <<now, priority, schedule, queue, paused, owner, finished>>

\* The jobs that worker w could take right now.
Takeable(w, j) ==
  /\ ~finished[j] /\ owner[j] = None
  /\ schedule[j] <= now
  /\ Works(w, queue[j]) /\ queue[j] \notin paused

GoesBefore(j, k) == \/ priority[j] < priority[k]
                    \/ priority[j] = priority[k] /\ schedule[j] < schedule[k]

Takes(w, j) == owner[j] = None /\ owner'[j] = w

\* A job is not performed before its scheduled_at.
NotBeforeScheduled == [][\A j \in Jobs, w \in Workers : Takes(w, j) => schedule[j] <= now]_obs

\* A worker takes a job only from a queue it is assigned to, and not from a paused queue.
RightQueue == [][\A j \in Jobs, w \in Workers :
                   Takes(w, j) => Works(w, queue[j]) /\ queue[j] \notin paused]_obs

\* A worker takes the job that goes first among those it could take: the
\* smallest priority, then the earliest scheduled_at.
TakesFirst == [][\A j \in Jobs, w \in Workers :
                   Takes(w, j) => ~\E k \in Jobs : Takeable(w, k) /\ GoesBefore(k, j)]_obs

\* Every job is finished in the end, as long as time passes and nothing stays paused.
EventuallyAllFinished == <>(\A j \in Jobs : finished[j])
=============================================================================
