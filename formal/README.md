# Formal models of GoodJob

This directory is an experiment. It follows two projects: [rails-formal](https://github.com/rafaelfranca/rails-formal) and [rack-proof](https://github.com/nateberkopec/rack-proof).

The experiment has three steps. First, write down what GoodJob promises. Second, describe GoodJob's design in [TLA+](https://lamport.azurewebsites.net/tla/tla.html), a language for specifying concurrent systems. Third, run a model checker called TLC. TLC tries every order in which the steps of a small configuration can happen, and it reports any order that breaks a promise.

## Three layers

1. **[IDEAL.md](IDEAL.md)** states in sentences what GoodJob promises. It is the reference. It describes how GoodJob should work, which is not always how GoodJob works today.
2. **The `*Ideal.tla` modules** state the same promises formally. There is one for each area: jobs, batches, concurrency controls, order, cron and retention. They contain no advisory locks, process records or after-commit hooks. They contain only things that an observer can see. Examples are which worker is performing a job, which worker the database records as its owner, and which execution records exist.
3. **The other `.tla` modules** are designs, such as `JobLock.tla` and `Batch.tla`. They are written in PlusCal, which reads like pseudocode. A design can describe today's code, an open pull request, or a proposal. Each design defines the variables of the ideal in its own terms. TLC then checks that every behaviour of the design keeps the promises.

Only the first two layers say what is right. When a design of today's code breaks a promise, that is a gap in GoodJob. The gaps are listed below.

## Running

```sh
bin/formal                  # everything that CI runs; about 35 seconds
bin/formal check batch      # only the checks whose name matches
bin/formal check --verbose  # print every check, not only the failures
bin/formal check --tlc      # use TLC, the reference checker; a few minutes
bin/formal translate        # translate every PlusCal algorithm again
bin/formal replay           # run the specs that replay each gap on the real code
```

`bin/formal` downloads its two tools to `tmp/formal/` the first time, and verifies their checksums.

- **[Manyan](https://github.com/soasme/manyan)** checks the models. It is a young model checker that is written in C, and it needs nothing else installed.
- **TLC** is the reference checker, from the [tlaplus releases](https://github.com/tlaplus/tlaplus/releases). It needs Java. `bin/formal` uses it to translate PlusCal and to detect a translation that is out of date. With `--tlc` it also runs the checks, which is slower and gives the same results.

`bin/formal` kills any check that takes longer than `CHECK_TIMEOUT`, which is 300 seconds by default. A model with an unbounded number of states would otherwise use all of the machine's memory.

## The ratchet

CI runs `bin/formal` on every pull request. It checks every promise of each model in every world. A world is a `.cfg` file of constants. It sets which processes exist, which faults can happen, and which design is checked.

GoodJob does not keep every promise today. [gaps.yml](gaps.yml) lists the ones that it breaks, each with a sentence that says what goes wrong. `bin/formal` compares what the checker finds with that list.

| What the checker finds | What `gaps.yml` says | Result |
|---|---|---|
| The promise holds. | nothing | pass |
| The promise is broken. | A gap declares it. | pass, as a known gap |
| The promise is broken. | nothing | **fail**: this is a new gap |
| The promise holds. | A gap declares it. | **fail**: remove it from the gap |

So the list can get shorter, and it cannot get longer without someone writing the new gap down.

Each gap has a `cause`, because a broken promise is not always a bug in GoodJob.

| Cause | Meaning |
|---|---|
| `code` | GoodJob should change. |
| `model` | The model or the promise is wrong, and GoodJob is fine. Fix the model or IDEAL.md. |
| `undecided` | We do not know yet which of those two it is. |
| `accepted` | A known limit that we do not plan to remove. |

Each gap also names the specs that replay it on the real code. CI runs those specs too. They assert that the gap exists, so a fix in Ruby makes one fail. That failure is the signal to change the design model to match the fix, and then to remove the gap from `gaps.yml`.

To close a gap:

1. Fix the Ruby. The replay spec for the gap now fails.
2. Change the design in the model's `.tla` file to match the fix, and run `bin/formal translate`.
3. Run `bin/formal`. It reports the promises that hold now. Remove them from the gap, and remove the gap when no promise is left.
4. Delete the replay spec, or turn it into an ordinary spec in `spec/` that asserts the fixed behaviour.

The worlds whose names start with `candidate` are not part of the ratchet. They describe a design that is meant to keep every promise, and they must keep all of them. [models.yml](models.yml) lists two more kinds of check that guard the models themselves: mutants and reachable states. The section on trusting the models explains them.

## Reading and editing a design

Each design is a PlusCal algorithm in a comment near the top of its file. That is the part to read.

- **A `process` is something that acts.** Examples are a worker thread, the cleanup, and the clock.
- **A label, such as `Perform:`, starts one step.** A step is atomic. It stands for one statement or one transaction, and other processes can only act between steps.
- **`await` makes a step wait** until its condition is true.
- **A `fair process` keeps going.** A process without `fair` may stop at any time. Faults are modelled that way: they happen, and then they stop.
- **A process named `trouble`** holds everything that goes wrong in that model.

Below the algorithm, between `BEGIN TRANSLATION` and `END TRANSLATION`, is TLA+ that the PlusCal translator generated. The checker runs that part. Do not edit it by hand.

After you change an algorithm, translate it again with `bin/formal translate`. That needs Java. `bin/formal translations` fails if an algorithm was edited and not translated, and CI runs it first.

## How to trust the models

A model that passes proves little by itself. Four checks give it meaning.

- **Are the promises strong enough?** Every promise has a mutant. A mutant is a one-line change that breaks the candidate design, and it must violate the promise. If no mutant can violate a promise, then that promise checks nothing.
- **Can the model do anything interesting?** The reachable states in `models.yml` show that jobs finish, retry, are released, and run twice. They also show that batches finish, are deleted, and run each callback.
- **Can any design keep all the promises?** The candidate designs keep every promise under every fault that is modelled. A candidate is a design and not code. Other designs could keep the promises as well.
- **Does the model match the code?** For each gap, a spec replays the failing sequence on the real code. The specs are the `*_spec.rb` files. This check covers violations only. Nothing yet connects a promise that holds in a model to the Ruby code. That would need a stress spec that runs real workers and checks the promises against the database.

A fifth check is done by hand. Every concurrency bug in the issue tracker should be a violation of some promise in IDEAL.md. If a bug cannot be stated as a violation, then a promise is missing.

## Where to find each finding

[#1941](https://github.com/bensheldon/good_job/issues/1941) lists the findings in plain language. This table connects each item there to the promise that it breaks and to the spec that replays it. [gaps.yml](gaps.yml) holds the same information in the form that `bin/formal` checks.

| Item in #1941 | Promise | Model | Replayed in |
|---|---|---|---|
| 1. A worker can finish a job that it no longer owns | `Fenced`, `FinishedIsFinal`, `OnePerformer` | `job_lock` | `job_lock/job_lock_spec.rb` |
| 2. Under the advisory strategy, a worker starts a job without checking its lock | `OwnerNamed` | `job_lock` | `job_lock/job_lock_spec.rb` |
| 3. A run that completed can be recorded as interrupted | `CompletionsRecorded` | `job_lock` | `job_lock/job_lock_spec.rb` |
| 4. A job can stay locked forever | `EventuallyFinished` | `job_lock` | `job_lock/job_lock_spec.rb` |
| 5. After a shutdown timeout, an interrupted job waits before it can run again | none; see the section on shutdown | `job_lock` | `job_lock/job_lock_spec.rb` |
| 6. A batch only finds out about a discarded job from that job's own check | `SuccessMeansNoneDiscarded`, `FinishedAfterCallbacks`, `CallbackFindsBatch` | `batch` | `batch/batch_spec.rb` |
| 7. A batch can finish before its callback job is inserted | `FinishedAfterCallbacks` | `batch` | `batch/batch_spec.rb`, with #1937 applied |
| 8. A batch never finishes if a process is killed at the wrong moment | `EventuallyJobsFinished`, `EventuallyFinished` | `batch` | `batch/batch_spec.rb` |
| 9. `on_discard` runs for a batch that has not been enqueued yet | `NoCallbacksWhileFilling` | `batch` | `batch/batch_spec.rb` |
| 10. A job that is added late can still trigger `on_discard` | `DiscardCallbackMeansDiscard` | `batch` | `batch/batch_spec.rb` |
| 11. Two jobs enqueued at the same moment can both pass `total_limit` | `TotalLimitKept` | `concurrency` | `concurrency/concurrency_spec.rb` |
| 12. Jobs of the same priority are taken in the order they were created | `TakesFirst` | `order` | `order/order_spec.rb` |
| 13. Cron can enqueue a second job for the same time | `OnePerTime` | `cron` | `cron/cron_spec.rb` |
| 14. Cleanup deletes jobs that belong to an unfinished batch | `BatchJobsKept` | `retention` | `retention/retention_spec.rb` |
| 15. Cleanup can delete a job that was just retried | `UnfinishedKept`, `KeptForRetention` | `retention` | `retention/retention_spec.rb` |
| 16. Cleanup can delete a batch that still has a job | `BatchOutlivesJobs` | `retention` | `retention/retention_spec.rb` |

## `job_lock`

This model describes how workers claim, perform and release one job under each `lock_strategy`. It has one job, and each process has one worker thread.

| In the model | Ruby |
|---|---|
| **`worker`**, one for each process | A worker thread. |
| `Look` | The dequeue query. Under `:advisory` it only reads its snapshot (`Job.perform_with_advisory_lock`). Under `:skiplocked` and `:hybrid` it also claims the row: the `UPDATE` in `with_row_lock_claim`. |
| `Lock` | Under `:advisory`, `pg_try_advisory_lock` in `with_advisory_lock_claim`. |
| `AdvisoryStart` | `Job#executable?`, and then the first transaction of `Job#perform`. |
| `RowStart` | The first transaction of `Job#perform(already_claimed: true)`. |
| `start_run` | In that same transaction, unfinished executions are marked as interrupted and `executions.create!` runs. |
| `Perform`, `end_run` | The job's code runs. Then `save!` or `destroy!` at the end of `Job#perform`, together with the execution. The job may retry or not. |
| `Unlock` | The advisory unlock when the claim block ends. |
| **`heartbeat`** | `Process#refresh`, called from `CapsuleTracker#renew`. Or, after the `LISTEN` connection was lost, the notifier registers again on a new connection. |
| **`cleanup`** | `Process.cleanup`. It calls `Job.release_process` for each process in `Process.inactive` and then deletes that process's row. |
| **`expiry`** | `Process::EXPIRED_INTERVAL` passes for a process that is dead. |
| **`trouble`** | Everything that goes wrong, as five branches. A process is killed, and its database sessions close. A process is asked to stop, its job does not finish within `shutdown_timeout`, and `Scheduler#shutdown` kills the job's thread. A live process stalls for longer than its heartbeat allows. The `LISTEN` connection of `Notifier::ProcessHeartbeat` is lost. A worker thread loses its connection in the middle of a job, and Active Record opens a new connection for the next query. |
| `finished`, `performedAt`, `lockedBy` | The columns `finished_at`, `performed_at` and `locked_by_id` of `good_jobs`. |
| `rec`, `session`, `fresh` | The row in `good_job_processes` and its `lock_type`. The advisory lock on that row. Whether `updated_at` is within `EXPIRED_INTERVAL`. |
| `recRunning`, `recInterrupted`, `recCompleted` | Rows in `good_job_executions`, grouped by what each row says about its run. |

Each world has three processes that use the same strategy.

- In the worlds without faults, two of the processes may be killed.
- In the worlds with faults, one process may be killed and two faults may happen. These worlds have names that end in `_faults`. A fault is one of three things. A worker thread loses its connection. A live process's heartbeat expires. Or, when `advisory_lock_heartbeat` is on, a live process loses its `LISTEN` connection.
- A database restart is modelled as both kinds of lost connection.
- In the worlds with names that end in `_stops`, one process may be asked to stop while its job is still running. Nothing else goes wrong.

### Today's design against the ideal

| Promise | Only killed processes | `:advisory` with faults | `:hybrid` with faults | `:skiplocked` with faults |
|---|---|---|---|---|
| `OnePerformer` | holds | holds | holds | **gap** |
| `OwnerNamed` | holds | **gap** | **gap** | **gap** |
| `Fenced` | holds | **gap** | **gap** | **gap** |
| `FinishedIsFinal` | holds | **gap** | **gap** | **gap** |
| `RunsRecorded` | holds | holds | holds | holds |
| `CompletionsRecorded` | holds | **gap** | **gap** | **gap** |
| `EventuallyFinished` | holds | holds | **gap** | **gap** |

When a process stops in an orderly way while its job is still running, every promise holds under every strategy. The section on shutdown below explains what today's design still does poorly there.

GoodJob's main README allows two rolling deploys: `:hybrid` together with `:advisory`, and `:hybrid` together with `:skiplocked`. Both keep every promise when there are no faults. The README forbids `:advisory` together with `:skiplocked`, and that combination breaks `OnePerformer`.

Four things in the code cause the gaps.

**A worker can complete a job that it no longer owns.** The `save!` at the end of `Job#perform` is an `UPDATE` that matches on the job's id only. A worker can lose a job in two ways. Cleanup can release the worker's claim, or the worker's advisory lock can be released when its connection is lost. That worker can still finish the job, put it back to retry, or clear the claim of the worker that owns the job now.

- This causes every `Fenced` gap.
- It also causes the `OwnerNamed` and `FinishedIsFinal` gaps. One worker finishes a job and another worker puts it back. A worker also starts on a job that is already finished.
- Under `:skiplocked` it breaks `OnePerformer` as well. A worker that lost the job finishes with a retry. A third worker then starts the job while the second worker is still running it, and the second worker never had a fault.
- Issue [#1927](https://github.com/bensheldon/good_job/issues/1927) reports the first step of this, after a Postgres restart.

**Under `:advisory`, a worker starts a job without checking that it still holds the lock.** A worker can lose its advisory lock after it claims a job and before it starts the job. When it starts, it writes its own id to `locked_by_id`. That overwrites the id of the worker that owns the job. This breaks `OwnerNamed`.

**A run that completed can be recorded as interrupted.** When a second worker starts a job, it marks the unfinished execution as interrupted. The first run can still complete after that, and its record keeps the `InterruptedError`. The executions then do not show that the job ran to its end twice. This breaks `CompletionsRecorded`.

**A claim can exist after its process record is deleted.** The sequence is:

1. A live process looks dead, and cleanup deletes its row.
2. The process still has its id in memory, and it claims a job with that id.
3. The process is killed before its next refresh, which would have created the row again.

`Process.cleanup` only looks at process rows, so nothing releases the job. Under `:skiplocked` and `:hybrid`, no worker claims the job again. This breaks `EventuallyFinished`.

`job_lock_spec.rb` replays these gaps on the real code.

The models have no clock, so they do not model time. In the code, every time comes from the clock of the process that asks. One process writes a heartbeat, and another process compares it with its own `EXPIRED_INTERVAL.ago`. The same is true of `locked_at` and of the check that `scheduled_at` has passed. IDEAL.md allows this as long as clocks agree within 5 seconds. `EXPIRED_INTERVAL` is five minutes, which is far more than that.

### Shutdown: no gap, but a delay

This is not a broken promise. IDEAL.md promises that an interrupted job is released in the end, and that holds. It is something today's design could do better.

It only happens when `shutdown_timeout` is set and a job runs longer than it. By default GoodJob waits for every job and kills nothing.

1. The timeout runs out, and `Scheduler#shutdown` kills the job's thread.
2. The thread's cleanup tries to release the job and to delete the process record. Both run inside a transaction.
3. Active Record rolls back any transaction that finishes in a thread that is being killed. Neither change is saved.

The job's row still names the dead process as its owner, and the process record still exists with a recent heartbeat. Cleanup in other processes leaves that record alone for five minutes.

- Under `:skiplocked` and `:hybrid`, no worker can claim the job during that time.
- Under `:advisory`, a worker can claim it at once. Until then, the dashboard shows the job as running.

The model checks this as `StoppedOwnsNothing`, which is a property of a design and not a promise. Today's design can reach a state where a stopped process still owns its job. The candidate cannot. A real release can only be a best effort: it cannot happen when the database is unreachable, or when the process is killed from outside.

`job_lock_spec.rb` replays this on the real code, with the same `Capsule#shutdown` that `good_job start` calls.

### The candidate design

The candidate is a design that keeps every promise in every world. It differs from today's design in six ways.

1. The write that completes a job also requires that `locked_by_id` is still the worker's own id. If the write matches no row, the job is not changed.
2. The worker writes the execution record whether or not it wrote the job. A completion replaces a mark that says the execution was interrupted.
3. Under `:skiplocked` and `:hybrid`, a worker starts a job only while the job's row still records that worker as the owner.
4. Under `:advisory`, a worker starts a job only while its database session still holds the advisory lock.
5. A claim is written only for a process that has a row. The statement that writes the claim checks this. Cleanup releases a process's claims and deletes its row in one step.
6. A process that stops releases its claims and deletes its record before it exits, in a thread that is not being killed. This is the best effort that the section on shutdown describes.

These things are not modelled yet:

- more than one job
- several threads in one process. Threads share `locked_by_id`, so a real version of the first change also needs to compare `locked_at`.
- `queue_select_limit`
- a completion that fails, and `release_lock_claim`
- the notifier changing a process to heartbeat liveness when it deregisters
- inline execution
- the dashboard's retry, discard and reschedule actions
- `GoodJob::Bulk`
- time. A heartbeat can expire at any moment in the model.

## `batch`

This model describes one batch of two jobs. The jobs finish, or are discarded, in different threads. Each thread then checks the batch. This README calls that check a pass. A pass decides whether to mark the batch and enqueue its callback jobs. Workers then perform the callback jobs, and cleanup deletes the batch after it is finished.

| In the model | Ruby |
|---|---|
| **`member`**, one for each job | A job of the batch, and the worker that performs it. |
| `Join` | `Batch#add`. A late job joins the batch while it runs. |
| `Perform` | The end of `Job#perform`. The job is saved as finished or as discarded. |
| `Pass`, and the `pass` macro | `BatchRecord#_continue_discard_or_finish`. It runs from the `perform_unlocked` callback of a job or of a callback job. It is one transaction that holds the batch's advisory lock. |
| **`callback`**, one for each callback | A callback job. `ActiveRecord.after_all_transactions_commit` inserts it if it was deferred. A worker performs it, and it deserializes its batch. The worker then makes its pass. |
| **`enqueuer`** | `Batch#enqueue`. On a batch that is still being filled, it sets `enqueued_at` and makes a pass in the same transaction. On a batch that was enqueued before, a first transaction clears `discarded_at`, `jobs_finished_at` and `finished_at`, and a second one (`Reopened`) makes a pass. |
| **`cleanup`** | `GoodJob.cleanup_preserved_jobs` deletes a finished batch. |
| **`trouble`** | The process is killed after it saves a job and before its pass. Or it is killed after a commit and before the insert that follows. |
| **`sweeper`** | Only in the candidate design. |
| `Deferred` | `Job.enqueue_after_commit?` for the classes of the callback jobs. |
| `discardedAt`, `jobsFinishedAt`, `finishedAt` | The columns of `good_job_batches`. |

The worlds cover two designs: `main`, and pull request [#1937](https://github.com/bensheldon/good_job/pull/1937). For each design, callback jobs are either enqueued inside the transaction or deferred until after it commits. Each of those is checked with no kill and with one kill.

One more world, `main_changing`, covers a batch that changes. The batch starts out still being filled. It can be enqueued twice, and a second job is added to it with `add` at any time.

### Today's design against the ideal

| Promise | `main` | #1937 |
|---|---|---|
| `CallbackOnce`, `CallbacksAfterJobs`, `JobsFinishedRecorded`, `DiscardCallbackMeansDiscard` | holds | holds |
| `SuccessMeansNoneDiscarded` | **gap** | **gap** |
| `FinishedAfterCallbacks`, `CallbackFindsBatch` | **gap** | **gap** |
| `EventuallyCallbacks` | **gap** | **gap** |
| `EventuallyJobsFinished`, `EventuallyFinished` | holds without a kill, **gap** with a kill | holds without a kill, **gap** with a kill |
| `NoCallbacksWhileFilling` | **gap** when the batch changes | not checked |

Five things in the code cause the gaps.

**A batch finds out about a discard only in the pass of the job that was discarded.** Suppose the pass of another job runs first.

- That pass sees that every job has finished and that `discarded_at` is empty. It enqueues `on_success`.
- The `on_finish` job can then run and finish the batch. After that, the pass of the discarded job enqueues `on_discard` on a batch that is already finished. Cleanup can delete the batch, and the callback job then fails with `ActiveJob::DeserializationError`.
- Cleanup can also delete the batch before the discarded job's pass runs. In that case `on_discard` is never enqueued.
- A batch that has no `on_discard` callback still breaks `SuccessMeansNoneDiscarded`.

**A pass cannot see a deferred callback job until the job is inserted.**

- On `main`, the pass that defers the callback job also finishes the batch. This is the bug that #1937 describes.
- With #1937, the pass of a second job finishes the batch. That pass was waiting for the batch's lock. It gets the lock when the first transaction commits. The first thread's after-commit hook takes the lock again only after that.
- #1937 handles a pass that starts while the callback job is being inserted. It does not handle a pass that starts before the insert.

**Only the process that finished a job makes that job's pass, and it makes the pass once.** If the process is killed after it saves the job and before its pass, no other process makes the pass. `jobs_finished_at` is never set, and the batch never finishes. The same happens when a callback job was deferred and the process is killed before the insert.

**`on_discard` does not wait for the batch to be enqueued.** A batch can still be receiving jobs through `add`. If one of its jobs is discarded, GoodJob enqueues `on_discard` at once. `on_finish` and `on_success` do wait until the batch is enqueued. This breaks `NoCallbacksWhileFilling`.

**A job that is added late can still cause `on_discard`.** A job can be added with `add` after the batch has finished. If that job is discarded, its pass enqueues `on_discard` on the finished batch. This breaks `DiscardCallbackMeansDiscard` and `FinishedAfterCallbacks`.

`batch_spec.rb` replays these gaps on the real code. The replay of the second gap needs #1937 applied.

### The candidate design

The candidate differs from today's design in five ways.

1. A pass reads discards from all of the batch's jobs. It does not read them only from the job that it was called for.
2. When a pass decides to enqueue a callback job, the same transaction records that the callback job is due. From then on, the callback job counts as unfinished.
3. A recurring task makes a pass over each unfinished batch, and it inserts the callback jobs that are due.
4. A pass acts on a discard only after the batch has been enqueued.
5. A pass does not count a job that was added after the batch's jobs had finished.

These things are not modelled yet:

- `Batch#retry`
- jobs that retry
- a callback job whose enqueue is halted
- batches in a database that lacks the `jobs_finished_at` column
- inline execution

## `concurrency`

This model describes jobs that share one concurrency label. They are enqueued against `total_limit` and performed against `perform_limit`. It has three jobs, a `total_limit` of two and a `perform_limit` of one.

| In the model | Ruby |
|---|---|
| **`job`**, one for each job | A job, and whichever thread is handling it. A killed process can move the job from outside, so its steps are chosen by where the job is (`st`) and not by a fixed sequence. Each branch has a comment that names its Ruby. |
| enqueue check, then insert | `Rule#check_enqueue` in the `before_enqueue` callback, and then the adapter's `INSERT`. |
| claim | A worker claims the job and `Job#perform` sets `performed_at`. |
| limit check | `Rule#check_perform` and `ConcurrencyClaim.claim`, which run while holding the label's advisory lock. |
| finish, then release | The job is saved as finished. `Job#release_concurrency_claims` then removes its claim and calls `promote_next`, which is the `promote` macro. |
| turned away, then promotion | `retry_on` puts a job that was turned away back with a backoff. `ConcurrencyClaim.job_finished` then applies a promotion that was left pending. |
| **`backoff`** | The backoff of a job that was put back runs out. |
| **`trouble`** | A process is killed in the middle of a job, or after it saves a job. |
| **`cleanup`** | `Process.cleanup` calls `ConcurrencyClaim.release_process` for a dead process. |

| Promise | Today |
|---|---|
| `PerformLimitKept` | holds, also when a process is killed |
| `EventuallyAllSettled` | holds, also when a process is killed |
| `TotalLimitKept` | **gap** |

**Two jobs that are enqueued at the same moment can both pass `total_limit`.** `check_enqueue` counts the unfinished jobs while it holds the label's advisory lock. Its transaction then ends, and that releases the lock before the job is inserted. Two enqueues can both count, both pass, and both insert. `enqueue_limit` is checked in the same place and has the same gap.

The candidate inserts the job while it still holds the lock. `concurrency_spec.rb` replays the gap on the real code.

These things are not modelled yet: `enqueue_limit`, throttles, more than one label on a job, and the faults of the `job_lock` model.

## `order`

This model describes which job a worker takes. It has two jobs, two workers that are assigned to different queues, a clock, a retry, and a queue that can be paused.

| In the model | Ruby |
|---|---|
| **`worker`**, `Take` | `Job.perform_with_lock`. The worker takes the first row of the dequeue query. `Candidate` is the query's `WHERE`, and `Ahead` is its `ORDER BY`, from `dequeueing_ordered`. |
| `Finish` | The end of `Job#perform`. The job is finished, or it is put back with a later `scheduled_at`. |
| **`clock`** | Time passes. |
| **`pauser`**, **`unpauser`** | `GoodJob.pause` and `GoodJob.unpause`. |
| `Sort` | `config.dequeue_query_sort`. |

| Promise | `created_at`, today's default | `scheduled_at` |
|---|---|---|
| `NotBeforeScheduled`, `RightQueue`, `EventuallyAllFinished` | holds | holds |
| `TakesFirst` | **gap** | holds |

**By default, jobs of the same priority are taken in the order in which they were created.** The promise is the earliest `scheduled_at`. [#1923](https://github.com/bensheldon/good_job/pull/1923) already deprecates the default. `order_spec.rb` replays the gap on the real code.

These things are not modelled yet: ordered queues such as `+a,b`, `queue_select_limit`, the poll interval, and clocks that disagree.

## `cron`

This model describes one cron entry and two processes. Each process enqueues the entry's jobs from its own timer. A process can restart and try the times that it missed, and cleanup deletes finished jobs.

| In the model | Ruby |
|---|---|
| **`cron`**, one for each process | A process that has cron enabled. It has three branches. Its timer fires for its next time (`CronManager#create_task`). It restarts, and works out which times to try again (`CronManager#create_graceful_tasks`). It tries one of those times. |
| the `insert` macro | `CronEntry#enqueue`. The unique index on `cron_key` and `cron_at` refuses a second row for the same time. |
| **`clock`** | Time passes. |
| **`worker`** | A worker performs a cron job. |
| **`cleanup`** | `GoodJob.cleanup_preserved_jobs` deletes a finished job. |
| **`dashboard`** | The dashboard disables or enables the entry. |

| Promise | Long retention | Short retention |
|---|---|---|
| `EveryTimeGetsItsJob`, `DisabledNotEnqueued` | holds | holds |
| `OnePerTime` | holds | **gap** |

**Cron can enqueue a second job for a time after cleanup deletes the first.** The unique index only works while the first job's row exists. If cleanup deletes the row, a process whose timer fires late enqueues the job again. So does a process that restarts within its grace period. With the default retention of 14 days this does not happen in practice.

The candidate differs in two ways. Cleanup keeps the row of a cron job for as long as a process may still try its time. And a timer that fires later than a set limit does not enqueue. `cron_spec.rb` replays the gap on the real code.

## `retention`

This model describes `GoodJob.cleanup_preserved_jobs`. It deletes the jobs of one batch, their executions, and the batch. Meanwhile jobs finish, time passes, and someone retries a finished job from the dashboard.

| In the model | Ruby |
|---|---|
| **`cleanup`** | One run of `GoodJob.cleanup_preserved_jobs`, as four steps. |
| `Pluck` | `jobs_query.pluck(:active_job_id)`. Cleanup collects the ids of finished jobs that are old enough. |
| `DeleteExecutions`, `DeleteJobs` | Two `delete_all` statements that delete by those ids. |
| `DeleteBatch` | `batches_query.delete_all`, which runs after no more jobs are left to delete. |
| **`job`**, **`batch`** | A worker performs a job. The batch finishes once all of its jobs are finished. |
| **`dashboard`** | `Job#retry_job` from the dashboard. |
| **`time`** | The retention period of a job, or of the batch, passes. |

| Promise | Today |
|---|---|
| `UnfinishedBatchKept`, `JobOutlivesExecutions` | holds |
| `BatchJobsKept` | **gap** |
| `UnfinishedKept`, `KeptForRetention` | **gap** |
| `BatchOutlivesJobs` | **gap** |

Three things in the code cause the gaps.

**Cleanup deletes jobs that belong to an unfinished batch.** It chooses jobs by their own `finished_at`. A job that finished early in a long-running batch is deleted while the batch is still running.

**Cleanup can delete a job that was just retried.** It collects ids first and deletes by id afterwards. If someone retries one of those jobs in between, cleanup deletes a job that is no longer finished.

**Cleanup can delete a batch that still has a job.** It chooses batches by their own `finished_at`. If a job in a finished batch is retried, cleanup can delete the batch while that job still refers to it.

The candidate checks each job again when it deletes it. The job must still be finished and old enough, and its batch must be finished. The candidate deletes a batch only after all of its jobs are gone. `retention_spec.rb` replays the gaps on the real code.

These things are not modelled yet: the separate retention period for discarded jobs, concurrency claims, process records, and cron rows, which the `cron` model covers.

## What could come next

- **The parts that each model leaves out.** Every section above ends with a list.
- **The reactor of [#1889](https://github.com/bensheldon/good_job/pull/1889).** A model could cover how a connection is replaced and how the process's advisory lock moves to the new connection. The design can be checked before it is written as code.
- **A stress spec.** It would run the models' actions in random order on real workers, and check the promises against the database after each step. This is the check that would connect a promise that holds in a model to the Ruby code.
