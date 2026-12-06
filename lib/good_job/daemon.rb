# typed: true
# frozen_string_literal: true

module GoodJob
  #
  # Manages daemonization of the current process.
  #
  class Daemon
    # The path of the generated pidfile.
    # @return [Pathname,String]
    attr_reader :pidfile

    # Create a new Daemon.
    # @param pidfile Pidfile path
    #: (pidfile: Pathname | String) -> void
    def initialize(pidfile:)
      @pidfile = pidfile
    end

    # Daemonizes the current process and writes out a pidfile.
    #: -> void
    def daemonize
      check_pid_dir
      check_pid
      ::Process.daemon(true)
      write_pid
    end

    private

    # Write the current process ID to the pidfile.
    #: -> void
    def write_pid
      File.open(pidfile, ::File::CREAT | ::File::EXCL | ::File::WRONLY) { |f| f.write(::Process.pid.to_s) }
      at_exit { File.delete(pidfile) if File.exist?(pidfile) } # rubocop:disable Lint/NonAtomicFileOperation
    rescue Errno::EEXIST
      check_pid
      retry
    end

    # Delete the pidfile.
    #: -> void
    def delete_pid
      File.delete(pidfile) if File.exist?(pidfile) # rubocop:disable Lint/NonAtomicFileOperation
    end

    # Abort unless the pidfile directory exists.
    #: -> void
    def check_pid_dir
      dirname = File.dirname(pidfile)
      return if Dir.exist?(dirname)

      abort "Pidfile directory \"#{dirname}\" doesn't exist. Aborting..."
    end

    # Abort if another process owns the pidfile, or delete a stale pidfile.
    #: -> void
    def check_pid
      case pid_status(pidfile)
      when :running, :not_owned
        abort "A server is already running. Check #{pidfile}"
      when :dead
        File.delete(pidfile)
      end
    end

    # Check the status of the process in a pidfile.
    # @param pidfile Pidfile path
    # @return One of +:exited+, +:dead+, +:running+ or +:not_owned+.
    #: (Pathname | String pidfile) -> Symbol
    def pid_status(pidfile)
      return :exited unless File.exist?(pidfile)

      pid = ::File.read(pidfile).to_i
      return :dead if pid.zero?

      ::Process.kill(0, pid) # check process status
      :running
    rescue Errno::ESRCH
      :dead
    rescue Errno::EPERM
      :not_owned
    end
  end
end
