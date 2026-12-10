# Formal models of GoodJob

This directory writes down how we expect GoodJob to work, in a form that a program can check. It follows two projects: [rails-formal](https://github.com/rafaelfranca/rails-formal) and [rack-proof](https://github.com/nateberkopec/rack-proof).

It describes the GoodJob that we want. Where GoodJob does not work that way yet, [gaps.yml](gaps.yml) says so.

## What is here

1. **[IDEAL.md](IDEAL.md)** states in sentences what GoodJob promises. It is the reference.
2. **A model for each area**, such as `batch/Batch.tla`. It has two parts.
   - **The promises** come first. They state the promises of IDEAL.md formally, in [TLA+](https://lamport.azurewebsites.net/tla/tla.html).
   - **The design** follows. It describes the steps that we expect GoodJob to take, in PlusCal, which reads like pseudocode.

   A model checker tries every order in which the steps can happen, and checks that every promise holds in each one.
3. **A spec for each area**, such as `batch/batch_spec.rb`. It says how the real code should behave in the situations that the model covers.
4. **[gaps.yml](gaps.yml)** lists the places where the real code does not behave that way yet.

The areas are `job`, `batch`, `concurrency`, `order`, `cron` and `retention`.

## Running

```sh
bin/formal                  # everything that CI runs for the models; about 20 seconds
bin/formal check batch      # only the checks whose name matches
bin/formal check --verbose  # print every check, not only the failures
bin/formal check --tlc      # use TLC, the reference checker
bin/formal translate        # translate every PlusCal algorithm again
bin/formal replay           # run the specs on the real code
```

`bin/formal` downloads its two tools to `tmp/formal/` the first time, and verifies their checksums.

- **[Manyan](https://github.com/soasme/manyan)** checks the models. It is a young model checker that is written in C, and it needs nothing else installed.
- **TLC** is the reference checker, from the [tlaplus releases](https://github.com/tlaplus/tlaplus/releases). It needs Java. `bin/formal` uses it to translate PlusCal and to detect a translation that is out of date. With `--tlc` it also runs the checks, which is slower and gives the same results.

`bin/formal` kills any check that takes longer than `CHECK_TIMEOUT`, which is 300 seconds by default. A model with an unbounded number of states would otherwise use all of the machine's memory.

## What CI checks

The workflow `.github/workflows/formal.yml` runs on every pull request. It has three steps.

1. **Every PlusCal algorithm is translated.** `bin/formal translations` fails if someone edited an algorithm and did not translate it again.
2. **Every model keeps its promises.** `bin/formal check` runs each promise in each world. A world is a `.cfg` file of constants. It sets which processes exist and what can go wrong.
3. **The real code behaves as the specs say, apart from the known gaps.** `bin/formal replay` runs the specs.

## The ratchet

GoodJob does not yet work the way the models say in every case. [gaps.yml](gaps.yml) lists each case, with a sentence that says what goes wrong.

Each gap has at least one example in a spec that is tagged with it:

```ruby
it "cannot finish the job", gap: "completion-not-fenced" do
```

The example asserts what GoodJob should do. Because the gap is declared, RSpec runs the example as pending and expects it to fail.

| What happens | What `gaps.yml` says | Result |
|---|---|---|
| An example passes. | nothing | pass |
| An example fails. | A gap covers it. | pass, as a known gap |
| An example fails. | nothing | **fail**: this is a new gap |
| An example passes. | A gap covers it. | **fail**: remove the gap |

So the list can get shorter, and it cannot get longer without someone writing the new gap down.

Each gap has a `cause`, because a difference between the code and a model is not always a bug in the code.

| Cause | Meaning |
|---|---|
| `code` | GoodJob should change. |
| `model` | The model or the promise is wrong, and GoodJob is fine. Fix the model or IDEAL.md. |
| `undecided` | We do not know yet which of those two it is. |
| `accepted` | A known limit that we do not plan to remove. |

To close a gap:

1. Fix the Ruby. The example for the gap now passes, and RSpec reports it as "expected pending to fail".
2. Remove the gap from `gaps.yml`, and remove the tag from the example.
3. Run `bin/formal`. It fails if a tag or a gap is left without its other half.

One limit is worth knowing. The models check the design, and the specs check the code. Nothing proves that the two match, apart from the examples. A change to the Ruby that no example covers can break a promise without CI noticing.

## Reading and editing a model

Each model is a PlusCal algorithm in a comment near the top of its file. That is the part to read. It has three sections, in this order.

1. **`variables`** lists what the model keeps track of, such as the columns of a job's row.
2. **`define`** starts with the promises, under the heading `THE PROMISES`. Each has a sentence above it that says what it means. A promise should only mention what an observer of GoodJob could see, and never how a step happens to work.
3. **The processes** are the design.

To read a process:

- **A `process` is something that acts.** Examples are a worker thread, the cleanup, and the clock.
- **A label, such as `Perform:`, starts one step.** A step is atomic. It stands for one statement or one transaction, and other processes can only act between steps.
- **`await` makes a step wait** until its condition is true.
- **A `fair process` keeps going.** A process without `fair` may stop at any time. Faults are modelled that way: they happen, and then they stop.
- **A process named `trouble`** holds everything that goes wrong in that model.

Below the algorithm, between `BEGIN TRANSLATION` and `END TRANSLATION`, is TLA+ that the PlusCal translator generated. The checker runs that part. Do not edit it by hand.

After you change an algorithm, translate it again with `bin/formal translate`. That needs Java.

## How to trust the models

A model that passes proves little by itself. [models.yml](models.yml) lists three more kinds of check that give it meaning.

- **`TypeOK` shows that the model is well formed.** It says that every variable holds the kind of value that it should, such as true or false, or one of a few named states. It is the customary first check of a TLA+ model, and it catches mistakes in the model itself.

- **Mutants show that each promise can fail.** A mutant is a one-line change that breaks the design on purpose, switched on by the `Mutant` constant. Each one must break its promise. If no mutant can break a promise, then that promise checks nothing.
- **Reachable states show that the model does something.** They show that jobs finish, retry, are released, and run twice, and that batches finish, are deleted, and run each callback. Each is written as its denial, such as `NeverFinished`, which the checker must refute.

One more check is done by hand. Every concurrency bug in the issue tracker should be a broken promise of IDEAL.md. If a bug cannot be stated that way, then a promise is missing.

## `job`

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
| **`cleanup`** | `Process.cleanup`. It releases the jobs of each process in `Process.inactive` and deletes that process's row. |
| **`expiry`** | `Process::EXPIRED_INTERVAL` passes for a process that is dead. |
| **`trouble`** | Everything that goes wrong, as five branches. A process is killed, and its database sessions close. A process is asked to stop, its job does not finish within `shutdown_timeout`, and `Scheduler#shutdown` kills the job's thread. A live process stalls for longer than its heartbeat allows. The `LISTEN` connection of `Notifier::ProcessHeartbeat` is lost. A worker thread loses its connection in the middle of a job, and Active Record opens a new connection for the next query. |
| `finished`, `performedAt`, `lockedBy` | The columns `finished_at`, `performed_at` and `locked_by_id` of `good_jobs`. |
| `rec`, `session`, `fresh` | The row in `good_job_processes` and its `lock_type`. The advisory lock on that row. Whether `updated_at` is within `EXPIRED_INTERVAL`. |
| `recRunning`, `recInterrupted`, `recCompleted` | Rows in `good_job_executions`, grouped by what each row says about its run. |

Each world has three processes.

- In the worlds with names that end in `_kills`, two of the processes may be killed.
- In the worlds with `_faults` in their names, one process may be killed and two faults may happen. A fault is one of three things. A worker thread loses its connection. A live process's heartbeat expires. Or, when `advisory_lock_heartbeat` is on, a live process loses its `LISTEN` connection. A database restart is both kinds of lost connection.
- In the worlds with names that end in `_stops`, one process may be asked to stop while its job is still running.
- Four worlds mix `:hybrid` with one other strategy, which is the rolling deploy that GoodJob's README allows.

The design expects six things that today's code does not do. Each is a gap in `gaps.yml`.

1. The write that completes a job also requires that `locked_by_id` is still the worker's own id. If the write matches no row, the job is not changed.
2. The worker writes the execution record whether or not it wrote the job. A completion replaces a mark that says the execution was interrupted.
3. Under `:skiplocked` and `:hybrid`, a worker starts a job only while the job's row still records that worker as the owner.
4. Under `:advisory`, a worker starts a job only while its database session still holds the advisory lock.
5. A claim is written only for a process that has a row. The statement that writes the claim checks this. Cleanup releases a process's claims and deletes its row in one step.
6. A process that stops releases its claims and deletes its record before it exits, in a thread that is not being killed. This is a best effort and not a promise, which is why `models.yml` lists `StoppedOwnsNothing` apart from the promises.

The model does not cover these things:

- more than one job
- several threads in one process. Threads share `locked_by_id`, so a real version of the first point also needs to compare `locked_at`.
- running `:advisory` and `:skiplocked` together, which GoodJob's README forbids
- `queue_select_limit`
- a completion that fails, and `release_lock_claim`
- inline execution
- the dashboard's retry, discard and reschedule actions
- `GoodJob::Bulk`
- time. A heartbeat can expire at any moment in the model.

## `batch`

This model describes one batch. Its jobs finish, or are discarded, in different threads. Each thread then checks the batch. This README calls that check a pass. A pass decides whether to mark the batch and enqueue its callback jobs. Workers then perform the callback jobs, and cleanup deletes the batch after it is finished.

| In the model | Ruby |
|---|---|
| **`member`**, one for each job | A job of the batch, and the worker that performs it. |
| `Join` | `Batch#add`. A late job joins the batch while it runs. |
| `Perform` | The end of `Job#perform`. The job is saved as finished or as discarded. |
| `Pass`, and the `pass` macro | `BatchRecord#_continue_discard_or_finish`. It runs from the `perform_unlocked` callback of a job or of a callback job. It is one transaction that holds the batch's advisory lock. |
| **`callback`**, one for each callback | A callback job. `ActiveRecord.after_all_transactions_commit` inserts it if it was deferred. A worker performs it, and it deserializes its batch. The worker then makes its pass. |
| **`enqueuer`** | `Batch#enqueue`. On a batch that is still being filled, it sets `enqueued_at` and makes a pass in the same transaction. On a batch that was enqueued before, a first transaction clears `discarded_at`, `jobs_finished_at` and `finished_at`, and a second one (`Reopened`) makes a pass. |
| **`sweeper`** | A recurring task that makes a pass over each unfinished batch. |
| **`cleanup`** | `GoodJob.cleanup_preserved_jobs` deletes a finished batch. |
| **`trouble`** | The process is killed after it saves a job and before its pass. |
| `Deferred` | `Job.enqueue_after_commit?` for the classes of the callback jobs. |
| `discardedAt`, `jobsFinishedAt`, `finishedAt` | The columns of `good_job_batches`. |

Four worlds have a batch of two jobs. Callback jobs are either enqueued inside the transaction or deferred until after it commits, and each of those is checked with no kill and with one kill. A fifth world, `changing`, has a batch that is still being filled at the start. It can be enqueued twice, and a second job is added to it with `add` at any time.

The design expects five things that today's code does not do. Each is a gap in `gaps.yml`.

1. A pass reads discards from all of the batch's jobs. It does not read them only from the job that it was called for.
2. When a pass decides to enqueue a callback job, the same transaction records that the callback job is due. From then on, the callback job counts as unfinished.
3. A recurring task makes a pass over each unfinished batch, and it inserts the callback jobs that are due.
4. A pass acts on a discard only after the batch has been enqueued.
5. A pass does not count a job that was added after the batch's jobs had finished.

The model does not cover these things: `Batch#retry`, jobs that retry, a callback job whose enqueue is halted, batches in a database that lacks the `jobs_finished_at` column, and inline execution.

## `concurrency`

This model describes jobs that share one concurrency label. They are enqueued against `total_limit` and performed against `perform_limit`. It has three jobs, a `total_limit` of two and a `perform_limit` of one.

| In the model | Ruby |
|---|---|
| **`job`**, one for each job | A job, and whichever thread is handling it. A killed process can move the job from outside, so its steps are chosen by where the job is (`st`) and not by a fixed sequence. Each branch has a comment that names its Ruby. |
| enqueue | `Rule#check_enqueue` in the `before_enqueue` callback, and the adapter's `INSERT`. |
| claim | A worker claims the job and `Job#perform` sets `performed_at`. |
| limit check | `Rule#check_perform` and `ConcurrencyClaim.claim`, which run while holding the label's advisory lock. |
| finish, then release | The job is saved as finished. `Job#release_concurrency_claims` then removes its claim and calls `promote_next`, which is the `promote` macro. |
| turned away, then promotion | `retry_on` puts a job that was turned away back with a backoff. `ConcurrencyClaim.job_finished` then applies a promotion that was left pending. |
| **`backoff`** | The backoff of a job that was put back runs out. |
| **`trouble`** | A process is killed in the middle of a job, or after it saves a job. |
| **`cleanup`** | `Process.cleanup` calls `ConcurrencyClaim.release_process` for a dead process. |

The design expects one thing that today's code does not do, and it is a gap in `gaps.yml`. GoodJob inserts the job while it still holds the lock under which it counted. Today the lock is released first.

The model does not cover these things: `enqueue_limit`, throttles, more than one label on a job, and the faults of the `job` model.

## `order`

This model describes which job a worker takes. It has two jobs, two workers that are assigned to different queues, a clock, a retry, and a queue that can be paused.

| In the model | Ruby |
|---|---|
| **`worker`**, `Take` | `Job.perform_with_lock`. The worker takes the first row of the dequeue query. `Candidate` is the query's `WHERE`, and `Ahead` is its `ORDER BY`, from `dequeueing_ordered`. |
| `Finish` | The end of `Job#perform`. The job is finished, or it is put back with a later `scheduled_at`. |
| **`clock`** | Time passes. |
| **`pauser`**, **`unpauser`** | `GoodJob.pause` and `GoodJob.unpause`. |

The design expects one thing that today's code does not do by default, and it is a gap in `gaps.yml`. Jobs of the same priority are taken by `scheduled_at`. The default is `created_at` until v5; see [#1923](https://github.com/bensheldon/good_job/pull/1923).

The model does not cover these things: ordered queues such as `+a,b`, `queue_select_limit`, the poll interval, and clocks that disagree.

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

The design expects two things that today's code does not do. Together they are one gap in `gaps.yml`.

1. Cleanup keeps the row of a cron job for as long as a process may still try its time.
2. A timer that fires later than a set limit does not enqueue.

## `retention`

This model describes `GoodJob.cleanup_preserved_jobs`. It deletes the jobs of one batch, their executions, and the batch. Meanwhile jobs finish, time passes, and someone retries a finished job from the dashboard.

| In the model | Ruby |
|---|---|
| **`cleanup`** | One run of `GoodJob.cleanup_preserved_jobs`, as three steps. |
| `Pluck` | `jobs_query.pluck(:active_job_id)`. Cleanup collects the ids of finished jobs that are old enough. |
| `DeleteJobs` | The statements that delete those jobs and their executions. |
| `DeleteBatch` | `batches_query.delete_all`, which runs after no more jobs are left to delete. |
| **`job`**, **`batch`** | A worker performs a job. The batch finishes once all of its jobs are finished. |
| **`dashboard`** | `Job#retry_job` from the dashboard. |
| **`time`** | The retention period of a job, or of the batch, passes. |

The design expects three things that today's code does not do. Each is a gap in `gaps.yml`.

1. Cleanup does not delete a job while the job's batch is unfinished.
2. When cleanup deletes a job, it checks again that the job is still finished and old enough.
3. Cleanup deletes a batch only after all of its jobs are gone.

The model does not cover these things: the separate retention period for discarded jobs, concurrency claims, process records, and cron rows, which the `cron` model covers.

## What could come next

- **The parts that each model leaves out.** Every section above ends with a list.
- **The reactor of [#1889](https://github.com/bensheldon/good_job/pull/1889).** A model could cover how a connection is replaced and how the process's advisory lock moves to the new connection. The design can be checked before it is written as code.
- **A stress spec.** It would run the models' steps in random order on real workers, and check the promises against the database after each step. That would connect the models to the Ruby far more closely than the examples do.
