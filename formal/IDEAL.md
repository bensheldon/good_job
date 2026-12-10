# What GoodJob promises

This page is the reference for how GoodJob should behave. It does not describe how GoodJob behaves today.

TLA+ modules state the same promises formally. Each is named `*Promises.tla`, and none of them contains anything about how GoodJob is built.

Sometimes today's code breaks a promise on this page. That is a gap in the code, and [gaps.yml](gaps.yml) lists it. It is not a reason to change this page.

Change this page first. If a promise is not written here, nothing checks it.

## Decisions

These decisions shape every promise below.

- **Jobs run at least once, not exactly once.** After a fault, a second worker may start a job while the first worker is still running it. GoodJob does not promise that this cannot happen.
- **The database is the source of truth for which worker has a job.** If the database no longer records a worker as the owner of a job, that worker cannot finish the job. It also cannot put the job back to retry, and it cannot undo that the job is finished.
- **GoodJob does not hide faults, as long as job records are preserved.** Every run of a job leaves its own execution record. If a run completed, its record says that it completed and gives its own outcome. This is true even if the worker had lost the job by then. Someone can find a double execution afterwards by reading the executions. When `preserve_job_records` is off, GoodJob deletes a finished job and its executions, and promises no trace.
- **Clocks agree within 5 seconds.** Each process uses its own clock. This page assumes that every process's clock is within 5 seconds of the database's clock. Synchronised servers are within milliseconds of each other, so 5 seconds is generous. It is also small enough that "not before `scheduled_at`" still means something. A heartbeat is given five minutes, so a clock that is 5 seconds off does not make a live process look dead. A promise about time holds to within 5 seconds. No other promise may depend on clocks agreeing more closely than that. When a time settles which worker has a job, the database's clock is the one that counts.
- **Order is promised for one worker, each time that worker looks for a job.** It is not promised across workers. Priority is strict. A low-priority job may wait for as long as higher-priority jobs keep arriving.
- **`perform_limit` counts owned jobs, not running jobs.** A job is owned when the database records a worker as its owner. If a fault leaves an old run still going, that run does not count.
- **A job that is waiting on a limit is not performed.** When it stops waiting, it is an ordinary job. Workers take it by priority like any other job. It has no place in line, and GoodJob does not reserve a released slot for it.
- **GoodJob recovers an interrupted job and starts it again.** It stays the same job. If the job came from cron, that cron time still has exactly one job.
- **A batch with a discarded job never runs `on_success`.**
- **A batch records two moments.** The first is when all of its jobs have finished. The second is when the batch itself is finished, which is when its callback jobs have also completed.

## Faults that GoodJob must survive

| Fault | Modelled |
|---|---|
| A process is killed at any point. | yes |
| A database connection is lost. It can be a worker thread's connection or the notifier's. The lost connection does not come back. Active Record opens a new connection, which is a new database session. The new session holds none of the advisory locks of the old one and listens on none of its channels. The Ruby thread carries on and may not notice. | yes |
| The database restarts, so every connection is lost at once. | yes, as both kinds of lost connection together |
| A process stalls, or cannot reach the database, for longer than the heartbeat allows. | yes |
| Two clocks disagree by up to 5 seconds. They can be the clocks of two processes, or of a process and the database. | no, because the models have no clock |
| Two clocks disagree by more than 5 seconds. | out of scope |

To survive a fault means two things. Every promise below still holds. And after the faults stop, the work finishes.

## One job

| Promise | In `JobPromises.tla` |
|---|---|
| Without a fault, only one worker performs a job at a time. A killed process does not count as a fault here, because a dead worker performs nothing. | `OnePerformer` |
| The database records which worker is performing the job. | `OwnerNamed` |
| Only the worker that the database records as the owner can finish the job or put it back to retry. | `Fenced` |
| A finished job stays finished, and no worker starts performing it. | `FinishedIsFinal` |
| Every run of the job's code has an execution record. Nothing else has one. | `RunsRecorded` |
| An execution record says that its run completed if, and only if, the run did complete. It does not matter which worker owns the job by then. | `CompletionsRecorded` |
| A job is finished in the end, after faults stop and as long as one worker survives. | `EventuallyFinished` |

## One batch

A batch is "opened" each time `enqueue` or `retry` is called on it. The section on batches that change explains this.

| Promise | In `BatchPromises.tla` |
|---|---|
| GoodJob enqueues each callback at most once for each time the batch is opened. | `CallbackOnce` |
| A batch that is still being filled runs no callbacks. | `NoCallbacksWhileFilling` |
| A batch is marked "jobs finished" only when all of its jobs have finished. GoodJob enqueues `on_success` and `on_finish` only after that mark, and the batch is finished only after that mark. | `JobsFinishedRecorded` |
| After all of a batch's jobs have finished, the batch is marked "jobs finished" in the end. | `EventuallyJobsFinished` |
| `on_success` and `on_finish` wait for every job. | `CallbacksAfterJobs` |
| If `on_success` runs, then no job was discarded. | `SuccessMeansNoneDiscarded` |
| If `on_discard` runs, then a job was discarded. | `DiscardCallbackMeansDiscard` |
| A batch is finished only after its jobs have finished and its callback jobs have completed. | `FinishedAfterCallbacks` |
| A callback job finds its batch. | `CallbackFindsBatch` |
| GoodJob enqueues every callback that is due, in the end. `on_finish` is always due. `on_discard` is due when a job was discarded. `on_success` is due when no job was discarded. | `EventuallyCallbacks` |
| If all of a batch's jobs finish, the batch is finished in the end. | `EventuallyFinished` |

## More promises

These promises were decided on 2026-12-08. Each section says where its promises are stated formally.

### Order

Stated formally in `order/OrderPromises.tla` as `NotBeforeScheduled`, `RightQueue`, `TakesFirst` and `EventuallyAllFinished`. Ordered queues and the poll interval are not modelled.

- A worker does not perform a job before the job's `scheduled_at`. This holds to within 5 seconds.
- A worker performs a job only if the worker is assigned to the job's queue. It does not perform the job while the job's queue or job class is paused.
- When a worker looks for a job, it considers the jobs that it could take. It takes the job with the smallest `priority`. If two jobs have the same priority, it takes the one with the earliest `scheduled_at`. With ordered queues, such as `+a,b`, the queue is compared before either of those.
- Some jobs are put back to run again. A job is put back when it retries, when its run is interrupted, or when it was waiting on a limit. A job that was put back is ordered by its new `scheduled_at`. It does not keep its old place.
- If a job is due and a worker is assigned to its queue, the job is performed in the end. The exception is when jobs that are ordered before it keep arriving.
- When a worker is free, it notices a due job within the poll interval. `LISTEN` and `NOTIFY` make this faster, but the promise never depends on them.

### Concurrency controls

Stated formally in `concurrency/ConcurrencyPromises.tla` as `TotalLimitKept`, `PerformLimitKept` and `EventuallyAllSettled`. `enqueue_limit` and throttles are not modelled.

- No more than `perform_limit` jobs with the same label are owned at once.
- A job that is waiting on a limit is not performed.
- A job that `perform_limit` turned away is not lost. After slots are released, it is an ordinary job again. A worker performs it when its turn comes by priority.
- GoodJob releases a slot if the slot's owner is dead, or if the owner lost the job and can no longer finish it.
- GoodJob checks the limit while the job is being executed. If the job is turned away, a worker has already claimed it. The job leaves an execution record that says it was turned away, and GoodJob puts it back. The job's own code does not run.
- No more than `total_limit` unfinished jobs have the same label. No more than `enqueue_limit` jobs with the same label are waiting. Both limits hold however the jobs are enqueued.
- GoodJob never inserts a job with concurrency controls in bulk. `GoodJob::Bulk` and `perform_all_later` insert such a job by itself, so that GoodJob checks it.
- If a job is over an enqueue limit, GoodJob does not enqueue it. The caller can tell through Active Job, because `perform_later` returns `false` and `successfully_enqueued?` is false.
- A throttle allows a count of jobs within a period. GoodJob enqueues, or starts, no more than that count within the period. This holds to within 5 seconds.

### Cron

Stated formally in `cron/CronPromises.tla` as `OnePerTime`, `DisabledNotEnqueued` and `EveryTimeGetsItsJob`.

- Each cron entry gets one job for each of its times, however many processes have cron enabled.
- Each process uses its own clock to decide that a cron time has come. A job can therefore be enqueued up to 5 seconds early or late.
- If a cron job is interrupted and started again, it is still the one job for its time. Cron does not enqueue another.
- If an entry is disabled in the dashboard, no process enqueues it.
- Each time of an enabled entry gets its job, as long as a cron process was running at that time and could reach the database. If no process could do that, GoodJob does not owe the job and does not enqueue it later. The exception is a time that falls within `cron_graceful_restart_period`.

### Shutdown

The job model covers a process that is asked to stop while its job is still running. The promises about one job, in the table above, cover what happens to that job afterwards.

- When a process is asked to stop, it takes no new jobs.
- A running job gets until `shutdown_timeout` to finish. By default that is forever, and GoodJob kills nothing.
- If a job did not finish, GoodJob recovers it and starts it again after the process is gone. The job's execution record says that it was interrupted, which is true.
- An interruption does not count as an attempt. Suppose a job never finishes within `shutdown_timeout`. Every deploy interrupts it, and GoodJob starts it again each time, without limit. A job can change this for itself by including `InterruptErrors`.
- A process that stops releases its jobs when it can, so that other workers can claim them at once. This is a best effort and not a promise. It cannot happen when the database is unreachable, or when the process is killed from outside. The promise is that the jobs are released in the end, when the process's heartbeat expires (`EventuallyFinished`).

### Batches that change

Stated formally in `batch/BatchPromises.tla`, with the promises in the table above. `Batch#retry` and jobs that retry are not modelled.

These promises follow the README. Calling `enqueue` on a batch again runs its callbacks again. Calling `add` adds jobs without doing so.

Opening a batch:

- Calling `enqueue` on a batch opens it again. The batch is no longer marked "jobs finished" and is no longer finished. When its jobs have finished, the callbacks run again.
- Calling `Batch#retry` on a discarded batch also opens it. The batch is no longer discarded. When its jobs have finished, the callbacks that are due run again. That includes `on_discard`, if a job is discarded again.
- A batch that is still being filled runs no callbacks, whatever its jobs have done. GoodJob considers callbacks only after the batch has been enqueued. After that, a batch with no jobs runs `on_finish` and `on_success`.

Adding jobs with `add`:

- If a job is added while the batch's jobs are still running, the batch waits for it like the others.
- If a job is added after the batch was marked "jobs finished", the batch takes the job and nothing else changes. The batch does not open again, and no callback runs for the added job.
- Because of this, "jobs finished" marks a moment that has passed. It is not a claim about every job that the batch has now. `JobsFinishedRecorded` covers the jobs that the batch had up to that moment.

Jobs and callbacks:

- A job that will be retried has not finished, and the batch waits for it.
- GoodJob enqueues `on_discard` when the first job in the batch is discarded. Other jobs may still be running at that point. GoodJob never enqueues `on_discard` before a job has been discarded.
- Callback jobs that are enqueued together run in no promised order. `on_finish` can run at the same time as `on_success` or `on_discard`.
- A callback job that is discarded has completed, and the batch can finish. A callback job that raised an error and will be retried has not completed.

### Retention

Stated formally in `retention/RetentionPromises.tla` as `UnfinishedKept`, `KeptForRetention`, `BatchJobsKept`, `UnfinishedBatchKept`, `BatchOutlivesJobs` and `JobOutlivesExecutions`. The rules for concurrency claims and process records are not modelled.

When GoodJob may delete a job:

- GoodJob never deletes an unfinished job.
- GoodJob deletes a finished job no sooner than its retention period after it finished. This holds to within 5 seconds. Discarded jobs can have their own retention period.
- When `preserve_job_records` is off, GoodJob may delete a finished job at once, together with its executions.
- If a job is part of a batch, GoodJob does not delete the job while the batch is unfinished. It does not matter how long ago the job finished.

The order of deletion:

- One rule covers every kind of row. GoodJob does not delete a row while another row depends on it, or while a promise still depends on it. The rows that depend on something are deleted first.
- For jobs, the order is executions, then jobs, then batches. GoodJob deletes a batch only after its jobs and callback jobs are gone. A job therefore never refers to a batch that is missing.
- GoodJob deletes a batch only after the batch is finished. A callback job therefore always finds its batch (`CallbackFindsBatch`).
- Cleanup is not one transaction. GoodJob may delete a job's executions before the job. For a moment, a job that is being cleaned up can exist without its executions. This affects only jobs that cleanup is already allowed to delete.

The same rule applies to the other kinds of row. These three follow from the rule and were not decided one by one:

- A concurrency claim depends on its job. GoodJob deletes the claim before the job or with it. A claim never outlives its job.
- Jobs depend on the process record of their owner. GoodJob deletes a process record only in the same step that releases the jobs it owns. Otherwise a job could stay owned by a process that has no record, and nothing would ever release it. `EventuallyFinished` depends on this.
- The promise of one job per cron time depends on the row of that job. GoodJob keeps the row for at least 5 seconds plus `cron_graceful_restart_period` after its time, whatever `preserve_job_records` says.
