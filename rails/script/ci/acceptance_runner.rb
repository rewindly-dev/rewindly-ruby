# frozen_string_literal: true

require "fileutils"
require "json"
require "rbconfig"
require "tmpdir"
require "uri"

module RewindlyCI
  # Keeps acceptance subprocesses and their artifacts inside one CI run.
  class AcceptanceRunner
    OPT_INS = %w[
      REWINDLY_RAILS_ACCEPTANCE_POSTGRES
      REWINDLY_RAILS_ACCEPTANCE_PARALLEL
      REWINDLY_RAILS_ACCEPTANCE_SPLIT
    ].freeze
    DEFAULT_COMMAND = [RbConfig.ruby, "-S", "bundle", "exec", "rake", "test:acceptance"].freeze

    attr_reader :run_directory

    def initialize(env: ENV, command: DEFAULT_COMMAND, output: $stdout, error: $stderr, cleanup_timeout: 5)
      @env = env.to_h
      @command = command
      @output = output
      @error = error
      @cleanup_timeout = cleanup_timeout
    end

    def run
      validate_configuration!
      prepare_artifacts
      install_signal_handlers
      start_child
      status = wait_for_child
      code = status.exitstatus || 128 + status.termsig
      code.zero? ? validate_summary : code
    rescue ConfigurationError, ExecutionError => error
      @error.puts(error.message)
      error.is_a?(TimeoutError) ? 124 : 1
    rescue InterruptError => error
      @error.puts(error.message)
      error.signal == "INT" ? 130 : 143
    ensure
      cleanup_process_group
      close_output
      restore_signal_handlers
      @output.puts("Acceptance artifacts: #{@run_directory}") if @run_directory
    end

    class ConfigurationError < StandardError; end
    class ExecutionError < StandardError; end
    class TimeoutError < ExecutionError; end

    class InterruptError < StandardError
      attr_reader :signal

      def initialize(signal)
        @signal = signal
        super("Acceptance interrupted by #{signal}")
      end
    end

    private

    def validate_configuration!
      missing = OPT_INS.reject { |key| @env[key] == "1" }
      raise ConfigurationError, "Set #{missing.join(', ')}=1 to run all acceptance tests" unless missing.empty?

      database_url = @env["REWINDLY_RAILS_ACCEPTANCE_DATABASE_URL"]
      uri = URI.parse(database_url.to_s)
      unless %w[postgres postgresql].include?(uri.scheme) && uri.host &&
        uri.path && !uri.path.empty? && uri.path != "/"
        raise ConfigurationError, "Set REWINDLY_RAILS_ACCEPTANCE_DATABASE_URL to an explicit PostgreSQL test database URL"
      end

      @binary = @env["REWINDLYD_BINARY"]
      unless @binary && File.file?(@binary) && File.executable?(@binary)
        raise ConfigurationError, "Set REWINDLYD_BINARY to an executable source-built rewindlyd"
      end
      @binary = File.realpath(@binary)
      @timeout = Float(@env.fetch("REWINDLY_RAILS_ACCEPTANCE_TIMEOUT", "180"))
      raise ConfigurationError, "REWINDLY_RAILS_ACCEPTANCE_TIMEOUT must be positive" unless @timeout.positive? && @timeout.finite?
    rescue URI::InvalidURIError
      raise ConfigurationError, "REWINDLY_RAILS_ACCEPTANCE_DATABASE_URL is invalid"
    rescue ArgumentError
      raise ConfigurationError, "REWINDLY_RAILS_ACCEPTANCE_TIMEOUT must be a positive number"
    end

    def prepare_artifacts
      root = File.expand_path(@env.fetch("REWINDLY_RAILS_ACCEPTANCE_LOG_DIR", "../../tmp/ci-acceptance"), __dir__)
      FileUtils.mkdir_p(root)
      @run_directory = Dir.mktmpdir("run-", root)
      @transcript = File.open(File.join(@run_directory, "acceptance.log"), "w")
      @transcript.sync = true
    end

    def install_signal_handlers
      @previous_handlers = %w[INT TERM].to_h do |signal|
        [signal, Signal.trap(signal) { @interrupted = signal }]
      end
    end

    def restore_signal_handlers
      @previous_handlers&.each { |signal, handler| Signal.trap(signal, handler) }
    end

    def start_child
      @reader, writer = IO.pipe
      child_env = @env.merge(
        "REWINDLYD_BINARY" => @binary,
        "REWINDLYD_PATH" => File.expand_path("rewindlyd", __dir__),
        "REWINDLY_RAILS_ACCEPTANCE_LOG_DIR" => @run_directory,
        "REWINDLY_RAILS_ACCEPTANCE_STRICT" => "1"
      )
      @child_pid = Process.spawn(child_env, *@command, pgroup: true, out: writer, err: [:child, :out])
      @output_thread = Thread.new do
        loop do
          chunk = @reader.readpartial(4096)
          @transcript.write(chunk)
          @output.write(chunk)
          @output.flush
        end
      rescue IOError
        nil
      end
    rescue SystemCallError => error
      raise ExecutionError, "Could not start acceptance tests: #{error.message}"
    ensure
      writer&.close
    end

    def wait_for_child
      deadline = monotonic_time + @timeout
      loop do
        raise InterruptError, @interrupted if @interrupted

        result = Process.waitpid2(@child_pid, Process::WNOHANG)
        if result
          @child_reaped = true
          return result.last
        end
        raise TimeoutError, "Acceptance timed out after #{@timeout} seconds" if monotonic_time >= deadline

        sleep 0.02
      end
    end

    def validate_summary
      path = File.join(@run_directory, "summary.json")
      raise ExecutionError, "Acceptance did not produce its strict test summary" unless File.file?(path)

      summary = JSON.parse(File.read(path))
      return 0 if summary.is_a?(Hash) && summary["success"] == true && summary["tests"].is_a?(Integer) &&
        summary["tests"] >= 4 && summary["tests"] == summary["expected_tests"] &&
        %w[failures errors skips].all? { |key| summary[key] == 0 }

      raise ExecutionError, "Acceptance summary contains skipped, missing, or failed tests"
    rescue JSON::ParserError
      raise ExecutionError, "Acceptance test summary is invalid JSON"
    end

    def cleanup_process_group
      return unless @child_pid

      signal_group("TERM")
      deadline = monotonic_time + @cleanup_timeout
      loop do
        reap_child
        break unless group_alive? && monotonic_time < deadline

        sleep 0.02
      end
      signal_group("KILL") if group_alive?
      Process.waitpid(@child_pid) unless @child_reaped
    rescue Errno::ECHILD
      nil
    end

    def reap_child
      return if @child_reaped

      @child_reaped = !Process.waitpid(@child_pid, Process::WNOHANG).nil?
    rescue Errno::ECHILD
      @child_reaped = true
    end

    def signal_group(signal)
      Process.kill(signal, -@child_pid)
    rescue Errno::ESRCH
      nil
    end

    def group_alive?
      Process.kill(0, -@child_pid)
      true
    rescue Errno::ESRCH
      false
    end

    def close_output
      @output_thread&.join(1)
      @reader&.close
      @output_thread&.join(1)
      @output_thread&.kill if @output_thread&.alive?
      @transcript&.close
    end

    def monotonic_time
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
