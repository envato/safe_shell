# frozen_string_literal: true

require_relative "safe_shell/version"

# Runs a command without a shell and returns its output.
#
# The command and its arguments are passed to the program directly, so shell
# metacharacters in them have no effect. Every method that runs the command
# sets `$?` to its `Process::Status`, as the backtick operator does, unless
# it raises `Errno::ECHILD`.
#
# @example
#   SafeShell.execute("ls", "-l", path)
module SafeShell
  # Raised by {SafeShell.execute!} when the command exits with a non-zero
  # status or is terminated by a signal. The message it composes names the
  # command and its arguments, but not the options passed with them, and
  # then the exit status or the signal, as in
  # `Shell command ["false"] failed with status 1`. It leaves out the pid,
  # so a command that fails the same way gives the same message each time.
  class CommandFailedException < RuntimeError
    # @return [String, nil] the program that was run
    attr_reader :command
    # @return [Array<String>] the arguments the program was given, without
    #   the options
    attr_reader :args
    # @return [Process::Status, nil] how the program exited; its
    #   +exitstatus+ is nil when a signal terminated it
    attr_reader :status
    # @return [String, nil] what the program wrote to stdout and stderr,
    #   less any stream redirected to a file
    attr_reader :output

    # Builds the exception. Without a message, one is composed from the
    # command, arguments and status when a command is given. The data is
    # nil, or empty for +args+, when not given.
    #
    # @param message [String, nil] the message, as for any exception
    # @param command [String, nil] the program that was run
    # @param args [Array<String>] its arguments, without the options
    # @param status [Process::Status, nil] how it exited
    # @param output [String, nil] what it wrote
    def initialize(message = nil, command: nil, args: [], status: nil, output: nil)
      @command = command
      @args = args
      @status = status
      @output = output
      message ||= "Shell command #{[command, *args].inspect} failed#{failure_outcome}" if command
      super(message)
    end

    private

    # The end of the message: " with status N", " with SIGNAME", or
    # " with signal N" for a signal Ruby has no name for; nil if the status
    # gives neither an exit status nor a signal.
    def failure_outcome
      if status&.exitstatus
        " with status #{status.exitstatus}"
      elsif status&.termsig
        name = failure_signal_name(status.termsig)
        name ? " with SIG#{name}" : " with signal #{status.termsig}"
      end
    end

    # The signal's name, or nil if Ruby has none for the number.
    def failure_signal_name(number)
      Signal.signame(number)
    rescue ArgumentError
      # JRuby raises for a number it has no name for.
      nil
    end
  end

  # Seconds a child gets to exit after a signal before the next step.
  GRACE_PERIOD = 1.0
  # Seconds between checks for the child having exited.
  POLL_INTERVAL = 0.01
  private_constant :GRACE_PERIOD, :POLL_INTERVAL

  # Runs a command and returns everything it writes to stdout and stderr as
  # one String. The command reads an empty stdin. The call returns once
  # every process holding stdout or stderr has closed them, so a background
  # process the command leaves running must redirect them.
  #
  # If the call is interrupted, by a timeout or a signal, the command is
  # terminated and reaped before the exception propagates. Only the
  # command's own process is signalled, not processes it started, unless
  # something else in the process reaped the command and its pid has been
  # given to another child. The README lists the cases in which the command
  # is left running or unreaped.
  #
  # @param command [#to_s] the program to run, found on the `PATH` the
  #   command will see if it has no directory component
  # @param args [Array<#to_s>] the program's arguments; none may be a Hash
  # @param stdout [String, Pathname, nil] path of a file to write stdout to
  #   instead of returning it; the file is truncated on each call
  # @param stderr [String, Pathname, nil] path of a file to write stderr to
  #   instead of returning it; the file is truncated on each call, and may
  #   be the same file as `stdout`
  # @param env [Hash{String => String, nil}, nil] environment variables to
  #   set for the command; a nil value unsets one
  # @return [String] the command's output: the bytes it wrote, tagged with
  #   `Encoding.default_external` and not transcoded to
  #   `Encoding.default_internal`
  # @raise [ArgumentError] if the command or an argument is a Hash, or a
  #   keyword other than `stdout`, `stderr` and `env` is given; no command
  #   is run
  # @raise [SystemCallError] if the program cannot be started
  #   (`Errno::ENOENT` if it is not found, `Errno::EACCES` if it is not
  #   executable) or a redirect file cannot be opened
  # @raise [Errno::ECHILD] if something else in the process reaps the
  #   command first, such as a `CHLD` trap handler that waits on children,
  #   or the kernel when `CHLD` is ignored. The command ran, but the output
  #   it would have returned and its status are lost: `$?` is not set, so it
  #   is nil, unchanged from the previous command, or whatever the other
  #   waiter reaped. A stream redirected to a file is still written.
  def self.execute(command, *args, stdout: nil, stderr: nil, env: nil)
    # A Hash here is options passed the old way. Raise rather than hand the
    # program its inspect text.
    # The Hash is left out of the message: it may hold credentials.
    if [command, *args].any? { |a| a.is_a?(Hash) }
      raise ArgumentError, "the command and its arguments cannot be a Hash; pass stdout:, stderr: and env: as keywords"
    end

    # Interrupts Ruby can defer (Thread#raise, which Timeout uses; Thread#kill;
    # the default signal handlers) are deferred except around the read and the
    # wait, so every descriptor and the pid are assigned when the ensure runs.
    # On CRuby an exception raised from a trap handler is not deferred.
    Thread.handle_interrupt(Object => :never) do
      # Giving the read end the external encoding as its internal encoding too
      # turns off transcoding to Encoding.default_internal.
      external = Encoding.default_external
      read_end, write_end = IO.pipe(external, external)
      new_stdout = new_stderr = nil
      pid = nil

      begin
        # Opened read-write: write-only blocks on a FIFO with no reader.
        new_stdout = stdout ? File.open(stdout, "w+") : write_end
        # One file for both streams is opened once, so the streams share an
        # offset and neither overwrites the other.
        new_stderr =
          if stderr.nil?
            write_end
          elsif stdout && File.identical?(new_stdout, stderr)
            new_stdout
          else
            File.open(stderr, "w+")
          end
        # A command that reads stdin gets EOF at once rather than blocking.
        spawn_opts = { in: File::NULL, out: new_stdout, err: new_stderr }

        # Passing the program as a two-element array forces Kernel#spawn to
        # exec it directly. A bare String with no further arguments would go
        # through /bin/sh -c whenever it contains shell metacharacters.
        program = [command.to_s, command.to_s]
        argv = args.map(&:to_s)
        spawn_args = env ? [env, program] : [program]

        pid = spawn(*spawn_args, *argv, spawn_opts)

        Thread.handle_interrupt(Object => :immediate) do
          write_end.close
          output = read_end.read
          begin
            Process.waitpid(pid)
          rescue Errno::ECHILD
            # Something else reaped the command, and its pid may already belong
            # to another child, which the ensure must not signal.
            pid = nil
            raise
          end
          pid = nil
          output
        end
      ensure
        begin
          # Close first: closing cannot block, and a child stuck writing to a
          # full pipe gets SIGPIPE (or EPIPE) and can exit. Neither a failing
          # close nor, on CRuby, a trap handler's exception may leave the rest
          # open.
          interruption = nil
          [read_end, write_end, new_stdout, new_stderr].each do |io|
            io.close if io && !io.closed?
          rescue SystemCallError, IOError
          rescue Exception => e
            interruption ||= e
          end
          raise interruption if interruption
        ensure
          # So $? reflects this call, not the previous one.
          terminate_and_reap(pid) if pid
        end
      end
    end
  end

  # Runs a command as {.execute} does, discarding its output.
  #
  # @param (see .execute)
  # @return [Boolean, nil] true if the command exited with status zero,
  #   false if it exited with another status, nil if it was terminated by a
  #   signal
  # @raise (see .execute)
  def self.execute?(*args, **opts)
    execute(*args, **opts)
    $?.success?
  end

  # Runs a command as {.execute} does, raising if it fails.
  #
  # @param (see .execute)
  # @return (see .execute)
  # @raise [CommandFailedException] if the command exits with a non-zero
  #   status or is terminated by a signal
  # @raise (see .execute)
  def self.execute!(command, *args, **opts)
    output = execute(command, *args, **opts)
    return output if $?.success?

    # The options are left out, since env may hold credentials for the
    # child process.
    raise CommandFailedException.new(
      command: command.to_s, args: args.map(&:to_s), status: $?, output: output
    )
  end

  # Reaps pid, sending TERM and then KILL if it is still running. Each wait
  # is one GRACE_PERIOD, so the call returns within about two grace periods,
  # or three if an exception lands in it. A child that has not died by then
  # is left, and $? is nil or unchanged.
  def self.terminate_and_reap(pid)
    return if Process.waitpid(pid, Process::WNOHANG)

    Process.kill("TERM", pid)
    return if reap_by(pid, now + GRACE_PERIOD)

    Process.kill("KILL", pid)
    reap_by(pid, now + GRACE_PERIOD)
  rescue Errno::ESRCH, Errno::ECHILD
    # Something else in this process has already reaped it.
  rescue SystemCallError
    # The child cannot be signalled (it changed uid, say). It is left running
    # if it has not exited, and the caller's exception stands.
    begin
      Process.waitpid(pid, Process::WNOHANG)
    rescue Errno::ECHILD
    end
  rescue Exception => interruption
    # On CRuby an exception raised from a trap handler is not deferred by
    # handle_interrupt, and a second one can land while the child is reaped.
    deadline = now + GRACE_PERIOD
    begin
      unless Process.waitpid(pid, Process::WNOHANG)
        Process.kill("KILL", pid)
        reap_by(pid, deadline)
      end
    rescue SystemCallError
    rescue Exception
      retry if now < deadline
    end
    raise interruption
  end
  private_class_method :terminate_and_reap

  # Waits until the deadline for pid to exit and reaps it. Returns pid once
  # reaped, or nil if it has not exited in time.
  def self.reap_by(pid, deadline)
    loop do
      reaped = Process.waitpid(pid, Process::WNOHANG)
      return reaped if reaped
      return nil if now > deadline

      sleep POLL_INTERVAL
    end
  end
  private_class_method :reap_by

  # A clock that cannot step backwards, for deadlines.
  def self.now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
  private_class_method :now
end
