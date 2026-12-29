# Formal specifications of GoodJob

This directory writes down how we expect GoodJob to work, in a form that a program can check. It follows two projects: [rails-formal](https://github.com/rafaelfranca/rails-formal) and [rack-proof](https://github.com/nateberkopec/rack-proof).

It describes the GoodJob that we want. Where GoodJob does not work that way yet, [gaps.yml](gaps.yml) says so.

## Words

This directory uses the standard words of [TLA+](https://lamport.azurewebsites.net/tla/tla.html), the language that the specifications are written in.

| Word | Meaning |
|---|---|
| specification | A precise description of how a system behaves: what it keeps track of, and the steps it can take. Each `.tla` file here is one. |
| PlusCal | A language for writing a specification as an algorithm, which reads like pseudocode. A translator turns it into TLA+. |
| property | Something that must be true of every behaviour of a specification. |
| invariant | A property that must be true in every state, such as "at most one worker performs the job". |
| liveness property | A property that says something happens in the end, such as "the job is finished". |
| model | A specification with values for its constants: how many processes there are, and what can go wrong. Each `.cfg` file here is one. |
| model checker | A program that tries every order in which the steps of a model can happen, and reports any order that violates a property. TLC is the standard one. |
| type invariant | An invariant that says every variable holds the kind of value that it should. By custom it is called `TypeOK`. |

Three more words are not from TLA+. A **gap** is a place where GoodJob's code does not do what a specification says. A **mutant** is a specification that was broken on purpose, to show that a property can fail. An **example** is one `it` block in an RSpec file.

## Decisions

These decisions shape every property in this document. Change this document first: if a property is not written here, nothing checks it. When today's code violates a property, that is a gap in the code, and [gaps.yml](gaps.yml) lists it. It is not a reason to change the property.

- **Jobs run at least once, not exactly once.** After a fault, a second worker may start a job while the first worker is still running it. GoodJob does not guarantee that this cannot happen.
- **The database is the source of truth for which worker has a job.** If the database no longer records a worker as the owner of a job, that worker cannot finish the job. It also cannot put the job back to retry, and it cannot undo that the job is finished.
- **GoodJob does not hide faults, as long as job records are preserved.** Every run of a job leaves its own execution record. If a run completed, its record says that it completed and gives its own outcome. This is true even if the worker had lost the job by then. Someone can find a double execution afterwards by reading the executions. When `preserve_job_records` is off, GoodJob deletes a finished job and its executions, and guarantees no trace.
- **Clocks agree within 5 seconds.** Each process uses its own clock. This page assumes that every process's clock is within 5 seconds of the database's clock. Synchronised servers are within milliseconds of each other, so 5 seconds is generous. It is also small enough that "not before `scheduled_at`" still means something. A heartbeat is given five minutes, so a clock that is 5 seconds off does not make a live process look dead. A property about time holds to within 5 seconds. No other property may depend on clocks agreeing more closely than that. When a time settles which worker has a job, the database's clock is the one that counts.
- **Order is guaranteed for one worker, each time that worker looks for a job.** It is not guaranteed across workers. Priority is strict. A low-priority job may wait for as long as higher-priority jobs keep arriving.
- **`perform_limit` counts owned jobs, not running jobs.** A job is owned when the database records a worker as its owner. If a fault leaves an old run still going, that run does not count.
- **A job that is waiting on a limit is not performed.** When it stops waiting, it is an ordinary job. Workers take it by priority like any other job. It has no place in line, and GoodJob does not reserve a released slot for it.
- **GoodJob recovers an interrupted job and starts it again.** It stays the same job. If the job came from cron, that cron time still has exactly one job.
- **A batch runs in rounds.** The maintainer decided the rules for batches below. The first `enqueue` starts the first round, which includes the jobs already added, even discarded ones. Every later `enqueue` starts a fresh round: it clears `discarded_at` and `finished_at`, and the callbacks can run again. Discards from earlier rounds do not count. A job from an earlier round joins the current round when it is retried.
- **Within a round, `on_success` never runs while one of the round's jobs is discarded.** That holds after `Job#retry_job` and after `Batch#retry`.
- **No callback runs before the first `enqueue`.** A job discarded before then runs `on_discard` at `enqueue`, unless it was retried first and no other job is discarded.
- **`on_discard` runs each time a round goes from having no discarded job to having one.** It does not run when a retried job is discarded again while another job stayed discarded. It does run again if every discarded job was retried first and then one is discarded.
- **A batch records two moments.** The first is when all of its jobs have finished. The second is when the batch itself is finished, which is when its callback jobs have also completed.

## Faults that GoodJob must survive

| Fault | Covered by a specification |
|---|---|
| A process is killed at any point. | yes |
| A database connection is lost. It can be a worker thread's connection or the notifier's. The lost connection does not come back. Active Record opens a new connection, which is a new database session. The new session holds none of the advisory locks of the old one and listens on none of its channels. The Ruby thread carries on and may not notice. | yes |
| The database restarts, so every connection is lost at once. | yes, as both kinds of lost connection together |
| A process stalls, or cannot reach the database, for longer than the heartbeat allows. | yes |
| Two clocks disagree by up to 5 seconds. They can be the clocks of two processes, or of a process and the database. | no, because the specifications have no clock |
| Two clocks disagree by more than 5 seconds. | out of scope |

To survive a fault means two things. Every property below still holds. And after the faults stop, the work finishes.

## What is here

1. **This document** states in sentences the properties that GoodJob must have. It is the reference. The decisions and the faults are below, and each area's section starts with its properties.
2. **A specification for each area**, such as `batch/Batch.tla`. It has two parts.
   - **Its invariants and properties** come first. They state the properties of this document formally.
   - **The algorithm** follows. It describes the steps that we expect GoodJob to take, in PlusCal.
3. **Models for each specification**, such as `batch/deferred_kills.cfg`.
4. **An RSpec file for each area**, such as `batch/batch_spec.rb`. It says how the real code should behave in the situations that the specification covers.
5. **[gaps.yml](gaps.yml)** lists the places where the real code does not behave that way yet.

The areas are `job`, `batch`, `concurrency`, `order`, `cron`, `retention` and `capsule`.

## Running

```sh
bin/formal                  # translations, then every check; about 30 seconds
bin/formal check batch      # only the checks whose name matches
bin/formal check --verbose  # print every check, not only the failures
bin/formal check --tlc      # use TLC, the standard model checker
bin/formal translate        # translate every PlusCal algorithm again
bin/formal replay           # run the RSpec files on the real code
```

`bin/formal` downloads its two tools to `tmp/formal/` the first time, and verifies their checksums.

- **[Manyan](https://github.com/soasme/manyan)** is the model checker that `bin/formal` uses by default. It is young and written in C, it reads the same files as TLC, and it needs nothing else installed.
- **TLC** is the standard model checker, from the [tlaplus releases](https://github.com/tlaplus/tlaplus/releases). It needs Java. `bin/formal` uses it to translate PlusCal and to detect a translation that is out of date. With `--tlc` it also runs the checks, which is slower and gives the same results.

`bin/formal` kills any check that takes longer than `CHECK_TIMEOUT`, which is 300 seconds by default. A specification with an unbounded number of states would otherwise use all of the machine's memory.

## What CI checks

The workflow `.github/workflows/formal.yml` runs on every pull request. It has three steps.

1. **Every PlusCal algorithm is translated.** `bin/formal translations` fails if someone edited an algorithm and did not translate it again.
2. **Every specification has its properties.** `bin/formal check` checks each property in each model.
3. **The real code behaves as the RSpec files say, apart from the known gaps.** `bin/formal replay` runs them.

## The ratchet

GoodJob does not yet work the way the specifications say in every case. [gaps.yml](gaps.yml) lists each case, with a sentence that says what goes wrong.

Each gap has at least one example that is tagged with it:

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

Each gap has a `cause`, because a difference between the code and a specification is not always a bug in the code.

| Cause | Meaning |
|---|---|
| `code` | GoodJob should change. |
| `spec` | The specification is wrong, and GoodJob is fine. Fix the specification, or the property in this document. |
| `undecided` | We do not know yet which of those two it is. |
| `accepted` | A known limit that we do not plan to remove. Its example asserts what GoodJob does today, and must pass. It is not pending, and nothing expects it to be closed. |

To close a gap:

1. Fix the Ruby. The example for the gap now passes, and RSpec reports it as "expected pending to fail".
2. Remove the gap from `gaps.yml`, and remove the tag from the example.
3. Run `bin/formal`. It fails if a tag or a gap is left without its other half.

One limit is worth knowing. The model checker checks the specifications, and RSpec checks the code. Nothing proves that the two match, apart from the examples. A change to the Ruby that no example covers can violate a property without CI noticing.

## Reading and editing a specification

Each specification is a PlusCal algorithm in a comment near the top of its file. That is the part to read. It has three sections, in this order.

1. **`variables`** lists what the specification keeps track of, such as the columns of a job's row.
2. **`define`** starts with the invariants and properties, under the heading `INVARIANTS AND PROPERTIES`. Each has a sentence above it that says what it means. A property should only mention what an observer of GoodJob could see, and never how a step happens to work.
3. **The processes** are the steps.

To read a process:

- **A `process` is something that acts.** Examples are a worker thread, the cleanup, and the clock.
- **A label, such as `Perform:`, starts one step.** A step is atomic. It stands for one statement or one transaction, and other processes can only act between steps.
- **`await` makes a step wait** until its condition is true.
- **A `fair process` keeps going.** A process without `fair` may stop at any time. Faults are specified that way: they happen, and then they stop.
- **A process named `trouble`** holds everything that goes wrong in that specification.

Below the algorithm, between `BEGIN TRANSLATION` and `END TRANSLATION`, is TLA+ that the PlusCal translator generated. The model checker runs that part. Do not edit it by hand.

After you change an algorithm, translate it again with `bin/formal translate`. That needs Java.

## How to trust the specifications

A specification that passes proves little by itself. [specs.yml](specs.yml) lists three kinds of check that give it meaning.

- **`TypeOK` shows that the specification is well formed.** It is the type invariant. It is the customary first check of a TLA+ specification, and it catches mistakes in the specification itself.
- **Mutants show that each property can fail.** A mutant is a one-line change that breaks the algorithm on purpose, switched on by the `Mutant` constant. Each one must violate its property. If no mutant can violate a property, then that property checks nothing. This is our own device and not a TLA+ convention.
- **Reachable states show that the specification does something.** They show that jobs finish, retry, are released, and run twice, and that batches finish, are deleted, and run each callback. Each is written as an invariant that says the state cannot happen, such as `NeverFinished`, which the model checker must refute.

One more check is done by hand. Every concurrency bug in the issue tracker should be a violation of a property in this document. If a bug cannot be stated that way, then a property is missing.

## `job`

This specification describes how workers claim, perform and release one job under each `lock_strategy`. It has one job, and each process has one worker thread.

### Properties

| Property | Name in `job/Job.tla` |
|---|---|
| Without a fault, only one worker performs a job at a time. A killed process does not count as a fault here, because a dead worker performs nothing. | `OnePerformer` |
| The database records which worker is performing the job. | `OwnerNamed` |
| Only the worker that the database records as the owner can finish the job or put it back to retry. | `Fenced` |
| A finished job stays finished, and no worker starts performing it. | `FinishedIsFinal` |
| Every run of the job's code has an execution record. Nothing else has one. | `RunsRecorded` |
| An execution record says that its run completed if, and only if, the run did complete. It does not matter which worker owns the job by then. | `CompletionsRecorded` |
| A job is finished in the end, after faults stop and as long as one worker survives. | `EventuallyFinished` |

At shutdown:

- When a process is asked to stop, it takes no new jobs.
- A running job gets until `shutdown_timeout` to finish. By default that is forever, and GoodJob kills nothing.
- If a job did not finish, GoodJob recovers it and starts it again after the process is gone. The job's execution record says that it was interrupted, which is true.
- An interruption does not count as an attempt. Suppose a job never finishes within `shutdown_timeout`. Every deploy interrupts it, and GoodJob starts it again each time, without limit. A job can change this for itself by including `InterruptErrors`.
- A process that stops releases its jobs when it can, so that other workers can claim them at once. This is a best effort and not a property. It cannot happen when the database is unreachable, or when the process is killed from outside. The property is that the jobs are released in the end, when the process's heartbeat expires (`EventuallyFinished`).

### The specification

| In the specification | Ruby |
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

Each model has three processes.

- In the models with names that end in `_kills`, two of the processes may be killed.
- In the models with `_faults` in their names, one process may be killed and two faults may happen. A fault is one of three things. A worker thread loses its connection. A live process's heartbeat expires. Or, when `advisory_lock_heartbeat` is on, a live process loses its `LISTEN` connection. A database restart is both kinds of lost connection.
- In the models with names that end in `_stops`, one process may be asked to stop while its job is still running.
- Four models mix `:hybrid` with one other strategy, which is the rolling deploy that GoodJob's README allows.

The specification expects six things that today's code does not do. Each is a gap in `gaps.yml`.

1. The write that completes a job also requires that `locked_by_id` is still the worker's own id. If the write matches no row, the job is not changed.
2. The worker writes the execution record whether or not it wrote the job. A completion replaces a mark that says the execution was interrupted.
3. Under `:skiplocked` and `:hybrid`, a worker starts a job only while the job's row still records that worker as the owner.
4. Under `:advisory`, a worker starts a job only while its database session still holds the advisory lock.
5. A claim is written only for a process that has a row. The statement that writes the claim checks this. Cleanup releases a process's claims and deletes its row in one step.
6. A process that stops releases its claims and deletes its record before it exits, in a thread that is not being killed. This is a best effort, as the properties above say. The specification still checks it, as `StoppedOwnsNothing`, and `specs.yml` marks it.

The specification does not cover these things:

- more than one job
- several threads in one process. Threads share `locked_by_id`, so a real version of the first point also needs to compare `locked_at`.
- running `:advisory` and `:skiplocked` together, which GoodJob's README forbids
- `queue_select_limit`
- a completion that fails, and `release_lock_claim`
- inline execution
- the dashboard's retry, discard and reschedule actions
- `GoodJob::Bulk`
- time. A heartbeat can expire at any moment in the specification.

## `batch`

This specification describes one batch. Its jobs finish, or are discarded, in different threads. Each thread then checks the batch. This README calls that check a pass. A pass decides whether to mark the batch and enqueue its callback jobs. Workers then perform the callback jobs, and cleanup deletes the batch after it is finished. The batch can also be enqueued again, retried, created by `Batch.enqueue_all`, given a running job from another batch, and changed from the dashboard.

### Properties

A batch is "opened" when it is first enqueued, and again each time `enqueue` or `retry` is called on it. A batch is "being filled" before its first enqueue, and while a call to `enqueue` or `retry` has not finished. The lists below the table explain this.

| Property | Name in `batch/Batch.tla` |
|---|---|
| GoodJob enqueues each callback at most once for each time the batch is opened. | `CallbackOnce` |
| A batch that is being filled runs no callbacks for that opening. | `NoCallbacksWhileFilling` |
| A batch is marked "jobs finished" only when all of its jobs have finished. GoodJob enqueues `on_success` and `on_finish` only after that mark, and the batch is finished only after that mark. | `JobsFinishedRecorded` |
| After all of a batch's jobs have finished, the batch is marked "jobs finished" in the end, and stays so. | `EventuallyJobsFinished` |
| `on_success` and `on_finish` wait for every job. | `CallbacksAfterJobs` |
| Within a round, `on_success` never runs while one of the round's jobs is discarded. | `SuccessMeansNoneDiscarded` |
| If `on_discard` runs, then a job was discarded since the batch was opened. A job that stays discarded does not run `on_discard` again. | `DiscardCallbackMeansDiscard` |
| `on_discard` runs only when the round goes from having no discarded job to having one. | `DiscardOnFirst` |
| A batch is finished only after its jobs have finished and its callback jobs have completed. | `FinishedAfterCallbacks` |
| A callback job finds its batch. | `CallbackFindsBatch` |
| GoodJob enqueues every callback that is due, in the end. `on_finish` is always due. `on_discard` is due when a job was discarded while no other job of the round was discarded. `on_success` is due when none of the round's jobs is discarded. | `EventuallyCallbacks` |
| If all of a batch's jobs finish, the batch is finished in the end, and stays so. | `EventuallyFinished` |

A batch can also change after it is created. These properties follow what GoodJob's main README says. Calling `enqueue` on a batch again runs its callbacks again. Calling `add` adds jobs without doing so.

Opening a batch:

- Calling `enqueue` on a batch opens it again and starts a fresh round. The batch is no longer marked "jobs finished", discarded or finished. It runs no callbacks until the call has added its jobs. When its jobs have finished, the callbacks run again.
- A discard from an earlier round does not count. A batch that discarded a job in one round, and is then enqueued again with jobs that succeed, runs `on_success` and `on_finish`.
- Calling `Job#retry_job` on one discarded job of a batch whose jobs have finished opens the batch too, in the same way. The batch stays discarded while another of its jobs is discarded.
- Calling `Batch#retry` on a discarded batch also opens it. The batch is no longer discarded. When its jobs have finished, the callbacks that are due run again. That includes `on_discard`, if a job is discarded again.
- `retry` and `enqueue` reset the batch however old the caller's instance of it is. Neither one needs the caller to reload the batch first.
- A batch that is still being filled runs no callbacks, whatever its jobs have done. A job that is discarded while the batch is filled still counts, and `on_discard` runs when the batch is enqueued, unless that job was retried first and no other job is discarded. After that, a batch with no jobs runs `on_finish` and `on_success`.
- `Batch.enqueue_all` behaves like `Batch#enqueue`. It runs no callbacks until it has added every job, and it checks the batch when it is done, even if concurrency limits refused every job.

Adding jobs with `add`:

- If a job is added while the batch's jobs are still running, the batch waits for it like the others. That is true of a job that was already running in another batch, too.
- If a job is added after the batch was marked "jobs finished", the batch takes the job and nothing else changes. The batch does not open again, and no callback runs for the added job.
- Because of this, "jobs finished" marks a moment that has passed. It is not a claim about every job that the batch has now. `JobsFinishedRecorded` covers the jobs that the batch had up to that moment.

Jobs and callbacks:

- A job that will be retried has not finished, and the batch waits for it.
- A job that is discarded from the dashboard counts like any other discarded job.
- GoodJob enqueues `on_discard` when the first job in the batch is discarded. Other jobs may still be running at that point. GoodJob never enqueues `on_discard` before a job has been discarded.
- `on_discard` runs each time the batch goes from having no discarded job to having one. After `Job#retry_job` or `Batch#retry` has retried every discarded job, a new discard runs it again. A retried job that is discarded again while another job stayed discarded does not.
- Callback jobs that are enqueued together run in no guaranteed order. `on_finish` can run at the same time as `on_success` or `on_discard`.
- A callback job that is discarded has completed, and the batch can finish. A callback job that raised an error and will be retried has not completed.

### The specification

| In the specification | Ruby |
|---|---|
| **`member`**, one for each job | A job of the batch, and the worker that performs it. |
| `Join` | `Batch#add`. A late job joins the batch while it runs. A moved job was already running in another batch, and its worker may have loaded it before it was moved. |
| `Perform` | The end of `Job#perform`. The job is saved as finished or as discarded. Or `Job#discard_job`, from the dashboard. In the same transaction, a discard is recorded on the batch as `discarded_at`, and `on_discard` is enqueued if the batch is enqueued. `discIn` records the round in which the job was discarded; the code tells rounds apart by comparing the job's `finished_at` with the batch's `discarded_at`. |
| `Pass`, and `PassOn` | `BatchRecord#_continue_discard_or_finish`, on the batch that the job is in when it finishes. It runs from the `perform_unlocked` callback of a job or of a callback job. It is one transaction that holds the batch's advisory lock. |
| **`callback`**, one for each callback | A callback job. `ActiveRecord.after_all_transactions_commit` inserts it if it was deferred. A worker performs it, and it deserializes its batch. The worker then makes its pass. |
| **`enqueuer`** | `Batch#enqueue`, or `Batch.enqueue_all`. A first transaction resets the batch: on a batch that was enqueued before, it starts a fresh round and clears `enqueued_at`, `discarded_at`, `jobs_finished_at` and `finished_at`. The first enqueue clears nothing. `AddJobs` adds the call's jobs one at a time, and a concurrency limit may refuse one. `Final` is a second transaction that sets `enqueued_at` and makes a pass. |
| **`retrier`** | `Batch#retry`. One transaction resets the batch, retries its discarded jobs, and makes a pass. |
| **`jobRetrier`** | `Job#retry_job` on a discarded job, for example from the dashboard. In one transaction, under the batch's lock, it clears `discarded_at` if no other job of the round is discarded. It may be called before the batch is first enqueued. If the batch's jobs had finished, it also opens the batch again, as `Batch#retry` does. |
| **`holder`** | Whoever holds the instance of `Batch` that `enqueue` and `retry` are called on. It may reload it. `mem` is what the instance holds. |
| **`sweeper`** | A recurring task that makes a pass over each unfinished batch. It runs only in the models with kills. |
| **`cleanup`** | `GoodJob.cleanup_preserved_jobs` deletes a finished batch. |
| **`trouble`** | The process is killed after it saves a job and before its pass. |
| `Deferred` | `Job.enqueue_after_commit?` for the classes of the callback jobs. |
| `discardedAt`, `jobsFinishedAt`, `finishedAt`, `enqueuedAt` | The columns of `good_job_batches`. |
| `round` | The round that the batch is in. The first enqueue starts round 1, and every later enqueue starts the next. |
| `openDiscard`, `discardDue`, `enq` | What an observer can tell: whether a job was discarded since the batch was opened, whether one was discarded while no other job of the round was, and how often each callback was enqueued since then. |

Each step reads the batch as a record, `Cur`, and writes back what it decides with the macro `apply`. That way one transaction can reset the batch and make a pass, as `Batch#retry` does.

Four models have a batch of two jobs. Callback jobs are either enqueued inside the transaction or deferred until after it commits, and each of those is checked with no kill and with one kill. Five more models each add one way to change a batch:

- `changing` has a batch that is still being filled at the start. It can be enqueued twice, and a second job is added to it with `add` at any time.
- `restage` has a batch that is enqueued again with a new job, and retried once, by a caller whose instance may be stale.
- `enqueue_all` has a batch that `Batch.enqueue_all` fills with two concurrency-limited jobs. A limit may refuse either.
- `dashboard` has a batch of two jobs, either of which may be discarded from the dashboard.
- `moved` has a batch that a running job from another batch is added to.
- `retry_job` has a batch of two jobs. `Job#retry_job` may be called twice, on whichever job is discarded at the time. So both jobs can be retried before either finishes, and a retry can race a job that is finishing.
- `retry_filling` is the same, for a batch that is still being filled, so a job can be retried before the first enqueue.

The sweeper is a backstop for faults, so it runs only in the models with kills. The other models check that, without a fault, whoever changes a batch makes the pass that the batch needs. This split is our own choice, and not a TLA+ convention.

The specification expects these things. Today's code does most of them:

1. A discard is recorded on the batch in the transaction that saves the discarded job. Since #1974. A pass does not find out about a discard only from the job that it was called for. Finishing a job needs no extra query.
2. `on_discard` is enqueued in that same transaction. Today it is enqueued after the job is unlocked, so another job's pass can finish the batch first, and `on_discard` is lost if the worker dies in between. That is the gap `batch-learns-of-discard-from-one-pass`.
3. When a pass decides to enqueue a callback job, the same transaction records that the callback job is due. From then on, the callback job counts as unfinished. Since #1945.
4. A recurring task makes a pass over each unfinished batch, and it inserts the callback jobs that are due. A gap.
5. `on_discard` waits until the batch has been enqueued. Since #1976.
6. A job that was added after the batch's jobs had finished changes nothing. A gap.
7. The reset of `Batch#enqueue` clears `enqueued_at`. Since #1953.
8. `Batch#retry` writes every column of its reset, whatever the instance holds. Since #1957.
9. The reset of a later `Batch#enqueue` starts a fresh round and clears `discarded_at`. The first keeps a discard from while the batch was filled. Since #1957 and #1974.
10. `Job#discard_job` records the discard on the batch and makes a pass, like a worker. Since #1974.
11. `Batch.enqueue_all` sets `enqueued_at` after it has added every job, and then makes a pass. Two gaps.
12. A worker makes its pass on the batch that the job is in when it finishes. A gap.
13. `Batch#retry` retries the jobs in the transaction that resets the batch, even when their class enqueues after the transaction commits. Since #1974.
14. `Job#retry_job` clears `discarded_at` if no other job of the round is discarded, under the batch's lock, and opens the batch again if its jobs had finished. Since #1974.

The specification does not cover these things:

- A callback class that cannot be loaded. The pass raises and rolls back, and nothing makes it again, so the batch never records that its jobs finished. This is an accepted limit: the gap `missing-callback-class-strands-batch` has `cause: accepted`, and its example asserts what GoodJob does today.
- jobs that retry inside a batch
- a callback job whose enqueue is halted
- batches in a database that lacks the `jobs_finished_at` column
- inline execution. The RSpec files use it, but the specification does not distinguish it.
- more than one batch. A moved job's other batch is outside the specification.
- job records that are not preserved. The specification keeps every job. When `preserve_job_records` deletes a discarded job, the query for other discarded jobs cannot see it. So `Job#retry_job` on another job, or `Batch#retry`, would clear `discarded_at`, and `on_success` could run although a job was discarded.
- clocks. The code tells rounds apart by timestamps. If workers' clocks differ, a job discarded just before the batch is enqueued again can count in the new round. The specification has no clock.
- a job that was already discarded when it is added to a batch. GoodJob does not notice it, and the specification adds only jobs that have not finished.

## `concurrency`

This specification describes jobs that share one concurrency label. They are enqueued against `total_limit` and performed against `perform_limit`. It has three jobs, a `total_limit` of two and a `perform_limit` of one.

### Properties

Stated in `concurrency/Concurrency.tla` as `TotalLimitKept`, `PerformLimitKept` and `EventuallyAllSettled`.

- No more than `perform_limit` jobs with the same label are owned at once.
- A job that is waiting on a limit is not performed.
- A job that `perform_limit` turned away is not lost. After slots are released, it is an ordinary job again. A worker performs it when its turn comes by priority.
- GoodJob releases a slot if the slot's owner is dead, or if the owner lost the job and can no longer finish it.
- GoodJob checks the limit while the job is being executed. If the job is turned away, a worker has already claimed it. The job leaves an execution record that says it was turned away, and GoodJob puts it back. The job's own code does not run.
- No more than `total_limit` unfinished jobs have the same label. No more than `enqueue_limit` jobs with the same label are waiting. Both limits hold however the jobs are enqueued.
- GoodJob never inserts a job with concurrency controls in bulk. `GoodJob::Bulk` and `perform_all_later` insert such a job by itself, so that GoodJob checks it.
- If a job is over an enqueue limit, GoodJob does not enqueue it. The caller can tell through Active Job, because `perform_later` returns `false` and `successfully_enqueued?` is false.
- A throttle allows a count of jobs within a period. GoodJob enqueues, or starts, no more than that count within the period. This holds to within 5 seconds.

### The specification

| In the specification | Ruby |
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

The specification expects one thing that today's code does not do, and it is a gap in `gaps.yml`. GoodJob inserts the job while it still holds the lock under which it counted. Today the lock is released first.

The specification does not cover these things: `enqueue_limit`, throttles, more than one label on a job, and the faults of the `job` specification.

## `order`

This specification describes which job a worker takes. It has two jobs, two workers that are assigned to different queues, a clock, a retry, and a queue that can be paused.

### Properties

Stated in `order/Order.tla` as `NotBeforeScheduled`, `RightQueue`, `TakesFirst` and `EventuallyAllFinished`.

- A worker does not perform a job before the job's `scheduled_at`. This holds to within 5 seconds.
- A worker performs a job only if the worker is assigned to the job's queue. It does not perform the job while the job's queue or job class is paused.
- When a worker looks for a job, it considers the jobs that it could take. It takes the job with the smallest `priority`. If two jobs have the same priority, it takes the one with the earliest `scheduled_at`. With ordered queues, such as `+a,b`, the queue is compared before either of those.
- Some jobs are put back to run again. A job is put back when it retries, when its run is interrupted, or when it was waiting on a limit. A job that was put back is ordered by its new `scheduled_at`. It does not keep its old place.
- If a job is due and a worker is assigned to its queue, the job is performed in the end. The exception is when jobs that are ordered before it keep arriving.
- When a worker is free, it notices a due job within the poll interval. `LISTEN` and `NOTIFY` make this faster, but the property never depends on them.

### The specification

| In the specification | Ruby |
|---|---|
| **`worker`**, `Take` | `Job.perform_with_lock`. The worker takes the first row of the dequeue query. `Candidate` is the query's `WHERE`, and `Ahead` is its `ORDER BY`, from `dequeueing_ordered`. |
| `Finish` | The end of `Job#perform`. The job is finished, or it is put back with a later `scheduled_at`. |
| **`clock`** | Time passes. |
| **`pauser`**, **`unpauser`** | `GoodJob.pause` and `GoodJob.unpause`. |

The specification expects one thing that today's code does not do by default, and it is a gap in `gaps.yml`. Jobs of the same priority are taken by `scheduled_at`. The default is `created_at` until v5; see [#1923](https://github.com/bensheldon/good_job/pull/1923).

The specification does not cover these things: ordered queues such as `+a,b`, `queue_select_limit`, the poll interval, and clocks that disagree.

## `cron`

This specification describes one cron entry and two processes. Each process enqueues the entry's jobs from its own timer. A process can restart and try the times that it missed, and cleanup deletes finished jobs.

### Properties

Stated in `cron/Cron.tla` as `OnePerTime`, `DisabledNotEnqueued` and `EveryTimeGetsItsJob`.

- Each cron entry gets one job for each of its times, however many processes have cron enabled.
- Each process uses its own clock to decide that a cron time has come. A job can therefore be enqueued up to 5 seconds early or late.
- If a cron job is interrupted and started again, it is still the one job for its time. Cron does not enqueue another.
- If an entry is disabled in the dashboard, no process enqueues it.
- Each time of an enabled entry gets its job, as long as a cron process was running at that time and could reach the database. If no process could do that, GoodJob does not owe the job and does not enqueue it later. The exception is a time that falls within `cron_graceful_restart_period`.

### The specification

| In the specification | Ruby |
|---|---|
| **`cron`**, one for each process | A process that has cron enabled. It has three branches. Its timer fires for its next time (`CronManager#create_task`). It restarts, and works out which times to try again (`CronManager#create_graceful_tasks`). It tries one of those times. |
| the `insert` macro | `CronEntry#enqueue`. The unique index on `cron_key` and `cron_at` refuses a second row for the same time. |
| **`clock`** | Time passes. |
| **`worker`** | A worker performs a cron job. |
| **`cleanup`** | `GoodJob.cleanup_preserved_jobs` deletes a finished job. |
| **`dashboard`** | The dashboard disables or enables the entry. |

The specification expects two things that today's code does not do. Together they are one gap in `gaps.yml`.

1. Cleanup keeps the row of a cron job for as long as a process may still try its time.
2. A timer that fires later than a set limit does not enqueue.

## `retention`

This specification describes `GoodJob.cleanup_preserved_jobs`. It deletes the jobs of one batch, their executions, and the batch. Meanwhile jobs finish, time passes, and someone retries a finished job from the dashboard.

### Properties

Stated in `retention/Retention.tla` as `UnfinishedKept`, `KeptForRetention`, `BatchJobsKept`, `UnfinishedBatchKept`, `BatchOutlivesJobs` and `JobOutlivesExecutions`.

When GoodJob may delete a job:

- GoodJob never deletes an unfinished job.
- GoodJob deletes a finished job no sooner than its retention period after it finished. This holds to within 5 seconds. Discarded jobs can have their own retention period.
- When `preserve_job_records` is off, GoodJob may delete a finished job at once, together with its executions.
- If a job is part of a batch, GoodJob does not delete the job while the batch is unfinished. It does not matter how long ago the job finished.

The order of deletion:

- One rule covers every kind of row. GoodJob does not delete a row while another row depends on it, or while a property still depends on it. The rows that depend on something are deleted first.
- For jobs, the order is executions, then jobs, then batches. GoodJob deletes a batch only after its jobs and callback jobs are gone. A job therefore never refers to a batch that is missing.
- GoodJob deletes a batch only after the batch is finished. A callback job therefore always finds its batch (`CallbackFindsBatch`).
- Cleanup is not one transaction. GoodJob may delete a job's executions before the job. For a moment, a job that is being cleaned up can exist without its executions. This affects only jobs that cleanup is already allowed to delete.

The same rule applies to the other kinds of row. These three follow from the rule and were not decided one by one:

- A concurrency claim depends on its job. GoodJob deletes the claim before the job or with it. A claim never outlives its job.
- Jobs depend on the process record of their owner. GoodJob deletes a process record only in the same step that releases the jobs it owns. Otherwise a job could stay owned by a process that has no record, and nothing would ever release it. `EventuallyFinished` depends on this.
- The property of one job per cron time depends on the row of that job. GoodJob keeps the row for at least 5 seconds plus `cron_graceful_restart_period` after its time, whatever `preserve_job_records` says.

### The specification

| In the specification | Ruby |
|---|---|
| **`cleanup`** | One run of `GoodJob.cleanup_preserved_jobs`, as three steps. |
| `Pluck` | `jobs_query.pluck(:active_job_id)`. Cleanup collects the ids of finished jobs that are old enough. |
| `DeleteJobs` | The statements that delete those jobs and their executions. |
| `DeleteBatch` | `batches_query.delete_all`, which runs after no more jobs are left to delete. |
| **`job`**, **`batch`** | A worker performs a job. The batch finishes once all of its jobs are finished. |
| **`dashboard`** | `Job#retry_job` from the dashboard. |
| **`time`** | The retention period of a job, or of the batch, passes. |

The specification expects three things. The first two are gaps in `gaps.yml`.

1. Cleanup does not delete a job while the job's batch is unfinished.
2. When cleanup deletes a job, it checks again that the job is still finished and old enough.
3. Cleanup deletes a batch only after all of its jobs are gone. Since #1974, retrying a job of a finished batch reopens the batch, so cleanup keeps it, and the example for this passes. Cleanup still chooses batches by their own `finished_at`, so a job added with `add` to a finished batch is not covered by an example.

The specification does not cover these things: the separate retention period for discarded jobs, concurrency claims, process records, and cron rows, which the `cron` specification covers.

## `capsule`

This specification describes one capsule in one live process. The capsule starts its schedulers, runs tasks on their thread pools, reports how much of its capacity is in use, and shuts down or restarts. It has no faults yet.

A **task** is anything that runs on a scheduler's thread pool. A job task looks for a job and performs it if it finds one. A housekeeping task is `warm_cache` or `cleanup`. A thread that runs a task of either kind holds a database connection, so the database connections are what the capacity limits protect.

### Properties

| Property | Name in `capsule/Capsule.tla` |
|---|---|
| A scheduler that other threads can find is ready to be used. | `VisibleIsReady` |
| No thread fails because it used a scheduler that was not ready. | `NoCrash` |
| The capsule's tasks hold at most one database connection for each thread of its schedulers, that is, the sum of their `max_threads`. Tasks of every kind count, and none runs outside the pools. | `ConnectionLimit` |
| A scheduler keeps at most `max_cache` future tasks. | `CacheBounded` |
| Once a scheduler is asked to shut down, none of its threads starts a task. A task that had started may still take a job. | `NoTaskAfterShutdown` |
| A capsule that has shut down has no task, whether running, waiting or in the future. | `StoppedIsIdle` |
| A scheduler's stats count every thread that has a task, of any kind, as active, and nothing else. A task that waits in the queue holds no connection, so it is not active. Active and available threads add up to `max_threads`, and neither is negative. | `StatsAccurate` |
| `idle?` is true only when no thread has a task. | `IdleMeansNoTasks` |
| A capsule that is asked to shut down finishes shutting down. | `EventuallyStopped` |
| Every ready job is performed in the end, unless the capsule is shut down. | `EventuallyPerformed` |

### The specification

| In the specification | Ruby |
|---|---|
| **`lifecycle`** | The code that owns the capsule. `Start`, `Build`, `Build2` and `Run` are `Capsule#start`: each scheduler makes its thread pool (`create_executor`) and adds itself to `Scheduler.instances`, and then `warm_cache` runs a task on each pool. `Stop` and `Drain` are `Scheduler#shutdown` with the default `shutdown_timeout` of -1. `Stopped` may go back to `Start`, which is `Capsule#restart`. |
| **`thread`**, `Max` for each scheduler | A thread of the scheduler's `ThreadPoolExecutor`. `Work` is `JobPerformer#next` for a job task. `Observe` is `task_observer`, or the observer of `warm_cache` or `cleanup`, which creates the next task. `TakeNext` takes a task from the queue or makes the thread ready. |
| `Post` | `ThreadPoolExecutor#post`: a ready thread takes the task, or it waits in the queue (`max_queue` is `max_threads`), or it is discarded. |
| **`caller`** | The `Notifier` on `NOTIFY`, after a job was enqueued: `Scheduler#create_thread`, which creates a task only if a thread is ready. Or `create_thread` for a job scheduled for later, which goes in the `TimerSet` if it has room. |
| **`timer`** | The `TimerSet`: a future task is due and goes to the pool. |
| **`poller`** | The `Poller`, which calls `create_thread` every `poll_interval`. |
| **`reader`** | `Process.process_state`, which reads `Scheduler.instances` and calls `Scheduler#stats` on each, and then `Capsule#idle?`. |
| `task`, `queue`, `cache` | What each pool thread runs. The pool's queue. The `TimerSet`. |
| `seen` | The last `active_threads` and `available_threads` that a reader got, with the true number of busy threads at that moment. |

The two properties about stats are close to their definitions in the specification, so they hold almost by construction. They are there to pin down what the numbers mean. The mutants `count_queued` and `idle_jobs_only` show that a different meaning would violate them.

Today's code does what the specification expects. #1943 made a scheduler create its thread pool before it registers itself, and #1954 made a scheduler drop the tasks that wait in its queue when it shuts down.

The specification does not cover these things:

- faults, such as a process killed while it starts, or a connection lost while it shuts down
- the `Notifier`, the `CronManager`, the `CapsuleTracker` and the shared executor. They hold database connections of their own, outside the schedulers' pools.
- a `shutdown_timeout` other than -1, and threads that are killed
- `create_thread` that is called with a queue name or a count, and `fanout`
- two threads that call `start`, `shutdown` or `restart` at the same time
- starting the capsule from `create_thread`
- `lower_thread_priority`, and a pool's idle threads that exit after `idletime`
- JRuby's `ready_worker_count`, which comes from Java's `getActiveCount` and is only approximate

## What could come next

- **The parts that each specification leaves out.** Every section above ends with a list.
- **The reactor of [#1889](https://github.com/bensheldon/good_job/pull/1889).** A specification could cover how a connection is replaced and how the process's advisory lock moves to the new connection. It can be checked before the code is written.
- **A stress test.** It would run the specifications' steps in random order on real workers, and check the invariants against the database after each step. That would connect the specifications to the Ruby far more closely than the examples do.
