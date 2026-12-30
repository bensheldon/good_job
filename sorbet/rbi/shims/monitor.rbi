# typed: true

# Ruby 4.1 made Monitor a core class named Thread::Monitor. Sorbet only knows it as ::Monitor.
Thread::Monitor = ::Monitor
