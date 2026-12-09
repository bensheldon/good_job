---------------------------- MODULE Concurrency ----------------------------
(* A design: jobs that share one concurrency label are enqueued against
   total_limit and performed against perform_limit, with the
   good_job_concurrency_claims table and the backoff behind it. README.md
   maps each action to its Ruby method. The promises are in
   ConcurrencyIdeal.tla. *)
EXTENDS Naturals, FiniteSets

CONSTANTS
  Jobs, TotalLimit, PerformLimit,
  MaxKills,   \* how many times a process may be killed between two of its steps
  Design,     \* "today" or "candidate"
  Mutant

VARIABLES
  st,     \* per job: where it is
  sched,  \* per job: its scheduled_at is "now" or "later"
  claim,  \* per job: its good_job_concurrency_claims row: "none", "waiting",
          \*   "granted", "pending" (PROMOTION_PENDING) or "promoted"
  hook,   \* per job: the step its worker still owes after saving the job
  kills

vars == <<st, sched, claim, hook, kills>>

\* st: "new"          not enqueued yet
\*     "checked"      passed the enqueue check, not inserted yet
\*     "refused"      over total_limit, not enqueued
\*     "queued"       in the table, waiting for a worker
\*     "checking"     claimed by a worker, performed_at set, limit not checked yet
\*     "performing"   passed the limit, code running
\*     "rejected"     over the limit, finishing its turned-away execution
\*     "interrupted"  its process was killed; the row still says performed_at
\*     "finished"

Init ==
  /\ st = [j \in Jobs |-> "new"]
  /\ sched = [j \in Jobs |-> "now"]
  /\ claim = [j \in Jobs |-> "none"]
  /\ hook = [j \in Jobs |-> "none"]
  /\ kills = 0

Unfinished(j) == st[j] \in {"queued", "checking", "performing", "rejected", "interrupted"}
\* The scope Job.running: performed_at set and not finished.
Running(j) == st[j] \in {"checking", "performing", "rejected", "interrupted"}

\* --- enqueue: the before_enqueue check, then the INSERT ---

\* Rule#check_enqueue: under the label's advisory lock, count the unfinished
\* jobs. Today the transaction ends, and the lock with it, before the job is
\* inserted. The candidate inserts while it still holds the lock.
EnqueueCheck(j) ==
  /\ st[j] = "new"
  /\ LET over == Cardinality({k \in Jobs : Unfinished(k)}) + 1 > TotalLimit
     IN st' = [st EXCEPT ![j] = IF over /\ Mutant # "skip_enqueue_check" THEN "refused"
                                 ELSE IF Design = "candidate" THEN "queued" ELSE "checked"]
  /\ UNCHANGED <<sched, claim, hook, kills>>

EnqueueInsert(j) ==
  /\ st[j] = "checked"
  /\ st' = [st EXCEPT ![j] = "queued"]
  /\ UNCHANGED <<sched, claim, hook, kills>>

\* --- perform ---

\* A worker claims the job and opens its execution: performed_at is set.
Take(j) ==
  /\ \/ st[j] = "queued" /\ sched[j] = "now"
     \/ st[j] = "interrupted"
  /\ st' = [st EXCEPT ![j] = "checking"]
  /\ UNCHANGED <<sched, claim, hook, kills>>

\* Rule#check_perform and ConcurrencyClaim.claim, under the label's advisory
\* lock and committed before it is released: count the other running jobs,
\* leaving out those that hold a claim that is not granted.
Check(j) ==
  /\ st[j] = "checking"
  /\ LET held == IF Mutant = "ignore_others" THEN 0
                 ELSE Cardinality({k \in Jobs \ {j} :
                        Running(k) /\ claim[k] \notin {"waiting", "pending", "promoted"}})
     IN IF held < PerformLimit
          THEN /\ st' = [st EXCEPT ![j] = "performing"]
               /\ claim' = [claim EXCEPT ![j] = "granted"]
          ELSE /\ st' = [st EXCEPT ![j] = "rejected"]
               /\ claim' = [claim EXCEPT ![j] = "waiting"]
  /\ UNCHANGED <<sched, hook, kills>>

\* ConcurrencyClaim.promote_next: one waiting job is made to run now. If it is
\* still finishing its turned-away execution, the promotion is left pending.
Promote(c) ==
  LET waiting == {k \in Jobs : c[k] = "waiting"}
  IN IF waiting = {} THEN /\ claim' = c /\ UNCHANGED sched
     ELSE \E k \in waiting :
            IF st[k] = "queued"
              THEN /\ claim' = [c EXCEPT ![k] = "promoted"]
                   /\ sched' = [sched EXCEPT ![k] = "now"]
              ELSE /\ claim' = [c EXCEPT ![k] = "pending"]
                   /\ UNCHANGED sched

\* The job's code ends and the job is saved as finished.
FinishPerform(j) ==
  /\ st[j] = "performing"
  /\ st' = [st EXCEPT ![j] = "finished"]
  /\ hook' = [hook EXCEPT ![j] = "release"]
  /\ UNCHANGED <<sched, claim, kills>>

\* Job#release_concurrency_claims, after the save: the job's claims go, and
\* a waiting job is promoted.
Release(j) ==
  /\ hook[j] = "release"
  /\ hook' = [hook EXCEPT ![j] = "none"]
  /\ Promote([claim EXCEPT ![j] = "none"])
  /\ UNCHANGED <<st, kills>>

\* The turned-away execution ends: retry_on puts the job back with a backoff.
FinishRejected(j) ==
  /\ st[j] = "rejected"
  /\ st' = [st EXCEPT ![j] = "queued"]
  /\ sched' = [sched EXCEPT ![j] = "later"]
  /\ hook' = [hook EXCEPT ![j] = "promotion"]
  /\ UNCHANGED <<claim, kills>>

\* ConcurrencyClaim.job_finished for a job that was put back: a promotion that
\* was left pending is applied.
ApplyPromotion(j) ==
  /\ hook[j] = "promotion"
  /\ hook' = [hook EXCEPT ![j] = "none"]
  /\ IF claim[j] = "pending"
       THEN /\ claim' = [claim EXCEPT ![j] = "promoted"]
            /\ sched' = [sched EXCEPT ![j] = "now"]
       ELSE UNCHANGED <<claim, sched>>
  /\ UNCHANGED <<st, kills>>

\* The backoff of a job that was put back runs out.
BackoffEnds(j) ==
  /\ Mutant # "no_backoff"
  /\ st[j] = "queued" /\ sched[j] = "later"
  /\ sched' = [sched EXCEPT ![j] = "now"]
  /\ UNCHANGED <<st, claim, hook, kills>>

\* --- a process is killed ---

\* In the middle of a job: the row keeps performed_at.
Kill(j) ==
  /\ kills < MaxKills /\ st[j] \in {"checking", "performing", "rejected"}
  /\ st' = [st EXCEPT ![j] = "interrupted"]
  /\ kills' = kills + 1
  /\ UNCHANGED <<sched, claim, hook>>

\* After saving a job and before the step that follows.
LoseHook(j) ==
  /\ kills < MaxKills /\ hook[j] # "none"
  /\ hook' = [hook EXCEPT ![j] = "none"]
  /\ kills' = kills + 1
  /\ UNCHANGED <<st, sched, claim>>

\* Process.cleanup: ConcurrencyClaim.release_process for a dead process.
ProcessCleanup(j) ==
  /\ st[j] = "interrupted" /\ claim[j] = "granted"
  /\ Promote([claim EXCEPT ![j] = "none"])
  /\ UNCHANGED <<st, hook, kills>>

Work(j) == \/ EnqueueCheck(j) \/ EnqueueInsert(j) \/ Take(j) \/ Check(j)
           \/ FinishPerform(j) \/ Release(j) \/ FinishRejected(j) \/ ApplyPromotion(j)

Next == \E j \in Jobs : Work(j) \/ BackoffEnds(j) \/ Kill(j) \/ LoseHook(j) \/ ProcessCleanup(j)
Spec == Init /\ [][Next]_vars
FairSpec == Spec /\ \A j \in Jobs : WF_vars(Work(j)) /\ WF_vars(BackoffEnds(j))

Ideal == INSTANCE ConcurrencyIdeal WITH
  unfinished <- {j \in Jobs : Unfinished(j)},
  performing <- {j \in Jobs : st[j] = "performing"},
  settled    <- {j \in Jobs : st[j] \in {"finished", "refused"}}

TotalLimitKept       == Ideal!TotalLimitKept
PerformLimitKept     == Ideal!PerformLimitKept
EventuallyAllSettled == Ideal!EventuallyAllSettled

\* --- states that must be reachable, each stated as its denial ---

NeverRefused  == \A j \in Jobs : st[j] # "refused"
NeverRejected == \A j \in Jobs : st[j] # "rejected"
NeverPromoted == \A j \in Jobs : claim[j] # "promoted"
NeverPending  == \A j \in Jobs : claim[j] # "pending"
=============================================================================
