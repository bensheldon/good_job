# typed: true
# frozen_string_literal: true

module GoodJob
  class Reactor
    # A single thread that runs one thing at a time: posted tasks, IO watcher
    # callbacks, and timers. Its state is only touched on its own thread; other
    # threads post tasks to its queue and wake it with a self-pipe.
    class Loop
      # A registered watcher or timer, canceled with #cancel.
      class Handle
        #: (Loop loop) -> void
        def initialize(loop)
          @loop = loop
          @canceled = Concurrent::AtomicBoolean.new(false)
        end

        #: () -> void
        def cancel
          @loop.wake if @canceled.make_true
          nil
        end

        #: () -> bool
        def canceled?
          @canceled.true?
        end
      end

      # @!visibility private
      class Timer < Handle
        #: Float
        attr_reader :due

        #: Numeric | ActiveSupport::Duration | nil
        attr_reader :interval

        #: Numeric
        attr_reader :jitter

        # Varies `seconds` by up to the fraction `jitter`, in both directions.
        #: ((Numeric | ActiveSupport::Duration) seconds, Numeric jitter) -> Float
        def self.jittered(seconds, jitter)
          return seconds.to_f if jitter.zero?

          seconds.to_f * (1 + (jitter.to_f * ((2 * Kernel.rand) - 1)))
        end

        #: (Loop loop, Float due, (Numeric | ActiveSupport::Duration)? interval, Proc callback, ?jitter: Numeric) -> void
        def initialize(loop, due, interval, callback, jitter: 0)
          super(loop)
          @due = due
          @interval = interval
          @jitter = jitter
          @callback = callback
        end

        #: (Float now) -> void
        def fire(now)
          @callback.call
        ensure
          if (interval = @interval)
            @due = now + Timer.jittered(interval, @jitter)
          else
            cancel
          end
        end
      end

      # @!visibility private
      class Watcher < Handle
        #: IO
        attr_reader :io

        #: (Loop loop, IO io, Proc callback) -> void
        def initialize(loop, io, callback)
          super(loop)
          @io = io
          @callback = callback
        end

        #: () -> void
        def fire
          @callback.call
        end
      end

      #: untyped
      attr_reader :clock

      #: (?name: String, ?clock: untyped) -> void
      def initialize(name: "pebble_bed", clock: Clock.new)
        @name = name
        @clock = clock
        @queue = Thread::Queue.new
        @timers = []
        @watchers = []
        @wake_reader, @wake_writer = IO.pipe
        @error_handlers = []
        @running = Concurrent::AtomicBoolean.new(false)
        @thread = nil
        @transition = Mutex.new
        # Makes the check of running? and the push one step, so that the loop
        # runs each task that it accepts.
        @enqueue = Mutex.new
        @starts = 0
        advancing = _ = clock
        advancing.on_advance { wake } if advancing.respond_to?(:on_advance)
      end

      # Counts a start; the first start launches the thread.
      #: () -> self
      def start
        @transition.synchronize do
          @starts += 1
          start_thread if @starts == 1
        end
        self
      end

      # Counts a stop; the stop that balances the last start stops the thread.
      # With `force: true`, stops regardless of outstanding starts. Returns whether
      # the thread has stopped.
      #: (?timeout: Numeric?, ?force: bool) -> bool
      def stop(timeout: nil, force: false)
        @transition.synchronize do
          return true if @starts.zero?

          @starts = force ? 0 : @starts - 1
          @starts.zero? ? stop_thread(timeout) : true
        end
      end

      #: () -> bool
      def running?
        @running.true?
      end

      # Whether the loop thread has ended, or never started. After a stop, the
      # thread ends when its current task and its queue are complete.
      #: () -> bool
      def finished?
        !@thread&.alive?
      end

      # Waits for the loop thread to end. Returns whether it ended.
      #: (?Numeric? timeout) -> bool
      def join(timeout = nil)
        thread = @thread
        return true if thread.nil? || on_thread?

        !thread.join(timeout).nil?
      end

      #: () -> bool
      def on_thread?
        !@thread.nil? && Thread.current == @thread #: as bool
      end

      # Runs the block on the loop thread and returns its Result. Called from the
      # loop thread, it runs immediately, so the Result is already resolved.
      #: () { () -> untyped } -> Result
      def post(&block)
        result = Result.new
        dispatch do
          result.fulfill(block.call)
        rescue Exception => e # rubocop:disable Lint/RescueException
          result.reject(e)
        end
        result
      end

      # Calls the block whenever `io` is readable.
      #: (IO io) { () -> untyped } -> Watcher
      def watch(io, &block)
        watcher = Watcher.new(self, io, guard(block))
        dispatch { @watchers << watcher }
        watcher
      end

      #: ((Numeric | ActiveSupport::Duration) seconds) { () -> untyped } -> Timer
      def after(seconds, &block)
        schedule(seconds, nil, block)
      end

      # `jitter` varies each interval by up to that fraction, in both
      # directions. Then timers that start together do not fire together.
      #: ((Numeric | ActiveSupport::Duration) seconds, ?jitter: Numeric) { () -> untyped } -> Timer
      def every(seconds, jitter: 0, &block)
        schedule(Timer.jittered(seconds, jitter), seconds, block, jitter: jitter)
      end

      # Errors raised by watchers and timers registered directly on the loop.
      #: () { (Exception) -> untyped } -> self
      def on_error(&block)
        @error_handlers << block
        self
      end

      #: () -> void
      def wake
        @wake_writer.write_nonblock(".", exception: false)
      rescue IOError
        nil
      end

      # @!visibility private
      # Runs the block on the loop thread: immediately when called from it,
      # otherwise queued.
      #: () { () -> untyped } -> void
      def dispatch(&block)
        if on_thread?
          block.call
        else
          enqueue!(block)
        end
        nil
      end

      # @!visibility private
      # Queues the block to run on the loop thread after the current task, even
      # when called from the loop thread. Returns false if the loop is stopped.
      #: () { () -> untyped } -> bool
      def defer(&block)
        accepted = false #: bool
        @enqueue.synchronize do
          if running?
            @queue << block
            accepted = true
          end
        end
        wake if accepted
        accepted
      end

      # @!visibility private
      # Calls the error handlers. If one raises, only warns: an exception here
      # would end the loop thread. An exit or a signal from a handler continues.
      #: (Exception error) -> void
      def report_error(error)
        return warn("#{@name}: #{error.class}: #{error.message}") if @error_handlers.empty?

        @error_handlers.each do |handler|
          handler.call(error)
        rescue SystemExit, SignalException
          raise
        rescue Exception => e # rubocop:disable Lint/RescueException
          warn("#{@name}: on_error raised #{e.class}: #{e.message}, for the error #{error.class}: #{error.message}")
        end
      end

      private

      #: (Proc block) -> void
      def enqueue!(block)
        @enqueue.synchronize do
          raise NotRunningError, "#{@name} is not running" unless running?

          @queue << block
        end
        wake
      end

      #: ((Numeric | ActiveSupport::Duration) seconds, (Numeric | ActiveSupport::Duration)? interval, Proc block, ?jitter: Numeric) -> Timer
      def schedule(seconds, interval, block, jitter: 0)
        timer = Timer.new(self, @clock.now + seconds, interval, guard(block), jitter: jitter)
        dispatch { @timers << timer }
        timer
      end

      #: (Proc block) -> Proc
      def guard(block)
        lambda do
          block.call
        rescue Exception => e # rubocop:disable Lint/RescueException
          report_error(e)
        end
      end

      #: () -> void
      def start_thread
        @thread&.join unless on_thread?
        @wake_reader, @wake_writer = IO.pipe if @wake_reader.closed?
        @running.make_true
        thread = Thread.new { run }
        thread.name = @name
        @thread = thread
      end

      #: (Numeric? timeout) -> bool
      def stop_thread(timeout)
        @enqueue.synchronize { @running.make_false }
        wake
        thread = @thread
        return true if on_thread? || thread.nil?

        !thread.join(timeout).nil?
      end

      #: () -> void
      def run
        while running?
          run_due_timers
          drain_queue
          break unless running?

          wait_for_activity
        end
      ensure
        drain_queue
        @timers.clear
        @watchers.clear
        # The next start opens a new pipe. A wake on the closed pipe does
        # nothing.
        @wake_writer.close
        @wake_reader.close
      end

      #: () -> void
      def drain_queue
        until @queue.empty?
          begin
            @queue.pop(true)&.call
          rescue ThreadError
            break
          rescue Exception => e # rubocop:disable Lint/RescueException
            report_error(e)
          end
        end
      end

      #: () -> void
      def run_due_timers
        now = @clock.now
        # Allocates only when a timer is due. The loop calls this on each pass.
        due = nil #: Array[Timer]?
        @timers.each do |timer|
          next if timer.canceled? || timer.due > now

          batch = due #: Array[Timer]?
          unless batch
            batch = []
            due = batch
          end
          batch << timer
        end
        # An earlier timer in the batch can cancel a later one.
        due&.sort_by!(&:due)&.each { |timer| timer.fire(now) unless timer.canceled? }
        @timers.reject!(&:canceled?)
      end

      # A watched IO closed by another thread while selecting raises; the closed
      # IO is pruned on the next pass.
      #: () -> void
      def wait_for_activity
        @watchers.reject! { |watcher| watcher.canceled? || watcher.io.closed? }
        readers = [@wake_reader, *@watchers.map(&:io)] #: Array[IO]
        # Steep can't infer IO.select's types for the unused write and error arrays.
        readable, = begin
          IO.select(readers, nil, nil, next_timeout) # steep:ignore UnresolvedOverloading
        rescue IOError, Errno::EBADF
          nil
        end
        return unless readable

        drain_wake_reader if readable.include?(@wake_reader)
        @watchers.each { |watcher| watcher.fire if !watcher.canceled? && readable.include?(watcher.io) }
      end

      #: () -> Float?
      def next_timeout
        due = nil #: Float?
        @timers.each { |timer| due = timer.due if !timer.canceled? && (due.nil? || timer.due < due) }
        return nil if due.nil?

        [due - @clock.now, 0.0].max
      end

      #: () -> void
      def drain_wake_reader
        loop { break unless @wake_reader.read_nonblock(1024, exception: false).is_a?(String) }
      end
    end
  end
end
