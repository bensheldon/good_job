------------------------- MODULE ConcurrencyPromises -------------------------
(* What GoodJob promises about the jobs that share one concurrency label.
   Nothing here knows about advisory locks, claims or backoff. *)
EXTENDS Naturals, FiniteSets

CONSTANTS Jobs, TotalLimit, PerformLimit

VARIABLES
  unfinished,  \* the jobs with the label that are enqueued and not finished
  performing,  \* of those, the ones that passed the limit and whose code is running
  settled      \* the jobs that are finished, or that were refused when enqueued

obs == <<unfinished, performing, settled>>

\* No more than total_limit unfinished jobs carry the label.
TotalLimitKept == Cardinality(unfinished) <= TotalLimit

\* No more than perform_limit jobs with the label are performed at once.
PerformLimitKept == Cardinality(performing) <= PerformLimit

\* A job that was turned away is not lost: every job is finished in the end.
EventuallyAllSettled == <>(settled = Jobs)
=============================================================================
