------------------------------ MODULE CronIdeal ------------------------------
(* What GoodJob promises about one cron entry. Nothing here knows about
   timers, the unique index or cleanup. *)
EXTENDS Naturals

CONSTANTS Times  \* the times of the entry

VARIABLES
  enqueued,  \* per time: how many jobs were ever enqueued for it
  enabled,   \* the entry is enabled in the dashboard
  covered    \* per time: a cron process was running then, reached the database, and tried

obs == <<enqueued, enabled, covered>>

\* One job per entry and time, however many processes have cron enabled.
OnePerTime == \A t \in Times : enqueued[t] <= 1

\* A disabled entry is not enqueued, by any process.
DisabledNotEnqueued == [][\A t \in Times : enqueued'[t] > enqueued[t] => enabled]_obs

\* Every time of an enabled entry gets its job, if a cron process was running then.
EveryTimeGetsItsJob == \A t \in Times : covered[t] => enqueued[t] >= 1
=============================================================================
