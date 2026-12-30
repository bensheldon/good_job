----------------------------- MODULE Concurrency -----------------------------
(* A specification of how we expect GoodJob to work: jobs that share one concurrency label are enqueued against
   total_limit and performed against perform_limit, with the
   good_job_concurrency_claims table and the backoff behind it. Written in
   PlusCal. README.md maps each step to its Ruby method. Its invariants and properties are at the top of
   the algorithm, in the define block. *)
EXTENDS Naturals, FiniteSets

CONSTANTS
  Jobs, TotalLimit, PerformLimit,
  MaxKills,   \* how many times a process may be killed between two of its steps
  Mutant

(* --algorithm Concurrency

variables
  \* Where each job is:
  \*   "new"          not enqueued yet
  \*   "refused"      over total_limit, not enqueued
  \*   "queued"       in the table, waiting for a worker
  \*   "checking"     claimed by a worker, performed_at set, limit not checked yet
  \*   "performing"   passed the limit, code running
  \*   "rejected"     over the limit, finishing its turned-away execution
  \*   "interrupted"  its process was killed; the row still says performed_at
  \*   "finished"
  st = [j \in Jobs |-> "new"],
  \* Each job's scheduled_at is "now" or "later".
  sched = [j \in Jobs |-> "now"],
  \* Each job's good_job_concurrency_claims row: "none", "waiting", "granted",
  \* "pending" (PROMOTION_PENDING) or "promoted".
  claim = [j \in Jobs |-> "none"],
  \* The step that a job's worker still owes after it saved the job.
  hook = [j \in Jobs |-> "none"],
  kills = 0;

define
  \* ==========================================================================
  \* INVARIANTS AND PROPERTIES. They state the properties in README.md, "concurrency".
  \* Each must hold in every order of the steps below, in every model.
  \* ==========================================================================

  \* No more than total_limit unfinished jobs carry the label.
  TotalLimitKept == Cardinality({j \in Jobs : st[j] \in {"queued", "checking", "performing", "rejected", "interrupted"}}) <= TotalLimit

  \* No more than perform_limit jobs with the label are performed at once.
  PerformLimitKept == Cardinality({j \in Jobs : st[j] = "performing"}) <= PerformLimit

  \* A job that was turned away is not lost: every job is finished in the end,
  \* or was refused when it was enqueued.
  EventuallyAllSettled == <>(\A j \in Jobs : st[j] \in {"finished", "refused"})

  \* The type invariant: every variable holds the kind of value that it should.
  \* This is not from README.md. It is the customary first check of a TLA+
  \* specification, and it catches mistakes in the specification itself.
  TypeOK ==
    /\ st \in [Jobs -> {"new", "refused", "queued", "checking", "performing", "rejected", "interrupted", "finished"}]
    /\ sched \in [Jobs -> {"now", "later"}]
    /\ claim \in [Jobs -> {"none", "waiting", "granted", "pending", "promoted"}]
    /\ hook \in [Jobs -> {"none", "release", "promotion"}]
    /\ kills \in 0..MaxKills

  \* ==========================================================================
  \* Helpers for the steps below.
  \* ==========================================================================

  Unfinished(j) == st[j] \in {"queued", "checking", "performing", "rejected", "interrupted"}
  \* The scope Job.running: performed_at set and not finished.
  Running(j) == st[j] \in {"checking", "performing", "rejected", "interrupted"}

  OverTotalLimit == Cardinality({k \in Jobs : Unfinished(k)}) + 1 > TotalLimit

  \* ConcurrencyClaim.claim counts the other running jobs, and leaves out those
  \* that hold a claim that is not granted.
  Held(j) == IF Mutant = "ignore_others" THEN 0
             ELSE Cardinality({k \in Jobs \ {j} :
                    Running(k) /\ claim[k] \notin {"waiting", "pending", "promoted"}})
end define;

\* ConcurrencyClaim.promote_next, given the claims as they are after a release:
\* one waiting job is made to run now. If it is still finishing its turned-away
\* execution, the promotion is left pending.
macro promote(claims) begin
  if {k \in Jobs : claims[k] = "waiting"} = {} then
    claim := claims;
  else
    with k \in {w \in Jobs : claims[w] = "waiting"} do
      if st[k] = "queued" then
        claim := [claims EXCEPT ![k] = "promoted"];
        sched[k] := "now";
      else
        claim := [claims EXCEPT ![k] = "pending"];
      end if;
    end with;
  end if;
end macro;

\* One job. A killed process can move it from outside, so its steps are
\* chosen by where the job is, not by a fixed sequence.
fair process job \in Jobs
begin
Step:
  while TRUE do
    either
      \* Rule#check_enqueue: under the label's advisory lock, count the
      \* unfinished jobs, and insert the job while still holding the lock.
      await st[self] = "new";
      if OverTotalLimit /\ Mutant # "skip_enqueue_check" then
        st[self] := "refused";
      else
        st[self] := "queued";
      end if;
    or
      \* A worker claims the job and opens its execution: performed_at is set.
      await (st[self] = "queued" /\ sched[self] = "now") \/ st[self] = "interrupted";
      st[self] := "checking";
    or
      \* Rule#check_perform and ConcurrencyClaim.claim, under the label's
      \* advisory lock and committed before it is released.
      await st[self] = "checking";
      if Held(self) < PerformLimit then
        st[self] := "performing";
        claim[self] := "granted";
      else
        st[self] := "rejected";
        claim[self] := "waiting";
      end if;
    or
      \* The job's code ends and the job is saved as finished.
      await st[self] = "performing";
      st[self] := "finished";
      hook[self] := "release";
    or
      \* Job#release_concurrency_claims, after the save: the job's claims go,
      \* and a waiting job is promoted.
      await hook[self] = "release";
      hook[self] := "none";
      promote([claim EXCEPT ![self] = "none"]);
    or
      \* The turned-away execution ends: retry_on puts the job back with a backoff.
      await st[self] = "rejected";
      st[self] := "queued";
      sched[self] := "later";
      hook[self] := "promotion";
    or
      \* ConcurrencyClaim.job_finished for a job that was put back: a promotion
      \* that was left pending is applied.
      await hook[self] = "promotion";
      hook[self] := "none";
      if claim[self] = "pending" then
        claim[self] := "promoted";
        sched[self] := "now";
      end if;
    end either;
  end while;
end process;

\* The backoff of a job that was put back runs out.
fair process backoff \in {<<"backoff", j>> : j \in Jobs}
begin
BackoffEnds:
  while TRUE do
    await Mutant # "no_backoff";
    await st[self[2]] = "queued" /\ sched[self[2]] = "later";
    sched[self[2]] := "now";
  end while;
end process;

\* A process is killed. Not fair: it happens, and then stops.
process trouble = <<"trouble">>
begin
Trouble:
  while TRUE do
    with j \in Jobs do
      await kills < MaxKills;
      either
        \* In the middle of a job: the row keeps performed_at.
        await st[j] \in {"checking", "performing", "rejected"};
        st[j] := "interrupted";
      or
        \* After saving a job, and before the step that follows.
        await hook[j] # "none";
        hook[j] := "none";
      end either;
      kills := kills + 1;
    end with;
  end while;
end process;

\* Process.cleanup: ConcurrencyClaim.release_process for a dead process.
process cleanup = <<"cleanup">>
begin
Clean:
  while TRUE do
    with j \in Jobs do
      await st[j] = "interrupted" /\ claim[j] = "granted";
      promote([claim EXCEPT ![j] = "none"]);
    end with;
  end while;
end process;

end algorithm; *)
\* BEGIN TRANSLATION (chksum(pcal) = "a7e63c72" /\ chksum(tla) = "d1676f84")
VARIABLES st, sched, claim, hook, kills

(* define statement *)
TotalLimitKept == Cardinality({j \in Jobs : st[j] \in {"queued", "checking", "performing", "rejected", "interrupted"}}) <= TotalLimit


PerformLimitKept == Cardinality({j \in Jobs : st[j] = "performing"}) <= PerformLimit



EventuallyAllSettled == <>(\A j \in Jobs : st[j] \in {"finished", "refused"})




TypeOK ==
  /\ st \in [Jobs -> {"new", "refused", "queued", "checking", "performing", "rejected", "interrupted", "finished"}]
  /\ sched \in [Jobs -> {"now", "later"}]
  /\ claim \in [Jobs -> {"none", "waiting", "granted", "pending", "promoted"}]
  /\ hook \in [Jobs -> {"none", "release", "promotion"}]
  /\ kills \in 0..MaxKills





Unfinished(j) == st[j] \in {"queued", "checking", "performing", "rejected", "interrupted"}

Running(j) == st[j] \in {"checking", "performing", "rejected", "interrupted"}

OverTotalLimit == Cardinality({k \in Jobs : Unfinished(k)}) + 1 > TotalLimit



Held(j) == IF Mutant = "ignore_others" THEN 0
           ELSE Cardinality({k \in Jobs \ {j} :
                  Running(k) /\ claim[k] \notin {"waiting", "pending", "promoted"}})


vars == << st, sched, claim, hook, kills >>

ProcSet == (Jobs) \cup ({<<"backoff", j>> : j \in Jobs}) \cup {<<"trouble">>} \cup {<<"cleanup">>}

Init == (* Global variables *)
        /\ st = [j \in Jobs |-> "new"]
        /\ sched = [j \in Jobs |-> "now"]
        /\ claim = [j \in Jobs |-> "none"]
        /\ hook = [j \in Jobs |-> "none"]
        /\ kills = 0

job(self) == /\ \/ /\ st[self] = "new"
                   /\ IF OverTotalLimit /\ Mutant # "skip_enqueue_check"
                         THEN /\ st' = [st EXCEPT ![self] = "refused"]
                         ELSE /\ st' = [st EXCEPT ![self] = "queued"]
                   /\ UNCHANGED <<sched, claim, hook>>
                \/ /\ (st[self] = "queued" /\ sched[self] = "now") \/ st[self] = "interrupted"
                   /\ st' = [st EXCEPT ![self] = "checking"]
                   /\ UNCHANGED <<sched, claim, hook>>
                \/ /\ st[self] = "checking"
                   /\ IF Held(self) < PerformLimit
                         THEN /\ st' = [st EXCEPT ![self] = "performing"]
                              /\ claim' = [claim EXCEPT ![self] = "granted"]
                         ELSE /\ st' = [st EXCEPT ![self] = "rejected"]
                              /\ claim' = [claim EXCEPT ![self] = "waiting"]
                   /\ UNCHANGED <<sched, hook>>
                \/ /\ st[self] = "performing"
                   /\ st' = [st EXCEPT ![self] = "finished"]
                   /\ hook' = [hook EXCEPT ![self] = "release"]
                   /\ UNCHANGED <<sched, claim>>
                \/ /\ hook[self] = "release"
                   /\ hook' = [hook EXCEPT ![self] = "none"]
                   /\ IF {k \in Jobs : ([claim EXCEPT ![self] = "none"])[k] = "waiting"} = {}
                         THEN /\ claim' = [claim EXCEPT ![self] = "none"]
                              /\ sched' = sched
                         ELSE /\ \E k \in {w \in Jobs : ([claim EXCEPT ![self] = "none"])[w] = "waiting"}:
                                   IF st[k] = "queued"
                                      THEN /\ claim' = [([claim EXCEPT ![self] = "none"]) EXCEPT ![k] = "promoted"]
                                           /\ sched' = [sched EXCEPT ![k] = "now"]
                                      ELSE /\ claim' = [([claim EXCEPT ![self] = "none"]) EXCEPT ![k] = "pending"]
                                           /\ sched' = sched
                   /\ st' = st
                \/ /\ st[self] = "rejected"
                   /\ st' = [st EXCEPT ![self] = "queued"]
                   /\ sched' = [sched EXCEPT ![self] = "later"]
                   /\ hook' = [hook EXCEPT ![self] = "promotion"]
                   /\ claim' = claim
                \/ /\ hook[self] = "promotion"
                   /\ hook' = [hook EXCEPT ![self] = "none"]
                   /\ IF claim[self] = "pending"
                         THEN /\ claim' = [claim EXCEPT ![self] = "promoted"]
                              /\ sched' = [sched EXCEPT ![self] = "now"]
                         ELSE /\ TRUE
                              /\ UNCHANGED << sched, claim >>
                   /\ st' = st
             /\ kills' = kills

backoff(self) == /\ Mutant # "no_backoff"
                 /\ st[self[2]] = "queued" /\ sched[self[2]] = "later"
                 /\ sched' = [sched EXCEPT ![self[2]] = "now"]
                 /\ UNCHANGED << st, claim, hook, kills >>

trouble == /\ \E j \in Jobs:
                /\ kills < MaxKills
                /\ \/ /\ st[j] \in {"checking", "performing", "rejected"}
                      /\ st' = [st EXCEPT ![j] = "interrupted"]
                      /\ hook' = hook
                   \/ /\ hook[j] # "none"
                      /\ hook' = [hook EXCEPT ![j] = "none"]
                      /\ st' = st
                /\ kills' = kills + 1
           /\ UNCHANGED << sched, claim >>

cleanup == /\ \E j \in Jobs:
                /\ st[j] = "interrupted" /\ claim[j] = "granted"
                /\ IF {k \in Jobs : ([claim EXCEPT ![j] = "none"])[k] = "waiting"} = {}
                      THEN /\ claim' = [claim EXCEPT ![j] = "none"]
                           /\ sched' = sched
                      ELSE /\ \E k \in {w \in Jobs : ([claim EXCEPT ![j] = "none"])[w] = "waiting"}:
                                IF st[k] = "queued"
                                   THEN /\ claim' = [([claim EXCEPT ![j] = "none"]) EXCEPT ![k] = "promoted"]
                                        /\ sched' = [sched EXCEPT ![k] = "now"]
                                   ELSE /\ claim' = [([claim EXCEPT ![j] = "none"]) EXCEPT ![k] = "pending"]
                                        /\ sched' = sched
           /\ UNCHANGED << st, hook, kills >>

Next == trouble \/ cleanup
           \/ (\E self \in Jobs: job(self))
           \/ (\E self \in {<<"backoff", j>> : j \in Jobs}: backoff(self))

Spec == /\ Init /\ [][Next]_vars
        /\ \A self \in Jobs : WF_vars(job(self))
        /\ \A self \in {<<"backoff", j>> : j \in Jobs} : WF_vars(backoff(self))

\* END TRANSLATION 

FairSpec == Spec

\* --- states that must be reachable, each stated as its denial ---

NeverRefused  == \A j \in Jobs : st[j] # "refused"
NeverRejected == \A j \in Jobs : st[j] # "rejected"
NeverPromoted == \A j \in Jobs : claim[j] # "promoted"
NeverPending  == \A j \in Jobs : claim[j] # "pending"
=============================================================================
