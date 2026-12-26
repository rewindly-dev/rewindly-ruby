# frozen_string_literal: true

require 'open3'
require 'timeout'
require 'net/http'

module Rewindly
  # Manages the rewindlyd daemon process.
  class Daemon
    class Error < Rewindly::Error; end

    BUNDLED_BINARY = File.expand_path('bin/rewindlyd', __dir__)
    DEFAULT_BINARY = 'rewindlyd'

    attr_reader :http_addr, :pid, :setup_except_tables_supported

    # @param binary [String, nil] Path to rewindlyd binary (default: uses binary_path)
    # @param http_addr [String] HTTP API address (default: "127.0.0.1:13000")
    # @param log_level [String, Symbol] Log level (default: "info")
    # @param db_type [String, Symbol] Database type (default: "mysql")
    # @param log_output [IO, nil] IO object to forward daemon logs to (default: nil, discards logs)
    # @param env [Hash, nil] Additional environment variables to pass to daemon
    def initialize(binary: nil, http_addr: '127.0.0.1:13000', log_level: 'info', db_type: 'mysql', log_output: nil,
                   env: nil)
      @binary = binary
      @http_addr = http_addr
      @log_level = log_level
      @db_type = db_type
      @log_output = log_output
      @env = env
      @pid = nil
      @process_thread = nil
    end

    # Returns the path to the rewindlyd binary.
    # Uses REWINDLYD_PATH environment variable if set.
    # @return [String]
    def self.binary_path
      ENV.fetch('REWINDLYD_PATH') { File.executable?(BUNDLED_BINARY) ? BUNDLED_BINARY : DEFAULT_BINARY }
    end

    # Starts the daemon process.
    # @param wait_timeout [Numeric] Timeout for waiting for daemon to be ready (default: 10)
    # @return [self]
    # @raise [Error] if daemon fails to start
    def start(wait_timeout: 10)
      return self if running?

      binary_cmd = @binary || self.class.binary_path
      spawn_daemon(binary_cmd)
      wait_for_ready(wait_timeout)
      self
    rescue Errno::ENOENT
      raise Error, "rewindlyd binary not found at '#{binary_cmd}'. " \
                   'Set REWINDLYD_PATH environment variable or pass binary: option.'
    end

    # Stops the daemon process.
    # @return [void]
    def stop
      return unless @pid

      Process.kill('TERM', @pid)
      if @process_thread && !@process_thread.join(5)
        Process.kill('KILL', @pid)
        @process_thread.join
      end
    rescue Errno::ESRCH
      # Process already dead
    ensure
      release_process_resources
    end

    # Returns true if the daemon is running.
    # @return [Boolean]
    def running?
      return false unless @pid

      Process.kill(0, @pid)
      true
    rescue Errno::ESRCH
      false
    end

    # Returns the control plane URL.
    # @return [String]
    def control_plane_url
      "http://#{@http_addr}"
    end

    private

    def release_process_resources
      @stdin&.close
      @stdout&.close
      @stderr&.close
      @stdout_thread&.kill
      @stderr_thread&.kill
      @pid = nil
      @process_thread = nil
      @stdout_thread = nil
      @stderr_thread = nil
      @stdin = @stdout = @stderr = nil
    end

    def check_process_alive!
      return unless @pid && !running?

      stop
      raise Error, 'Daemon exited before becoming ready'
    end

    def daemon_command(binary_cmd)
      [
        binary_cmd,
        '--http-addr', @http_addr,
        '--log-level', @log_level.to_s,
        '--db-type', @db_type.to_s
      ]
    end

    def spawn_daemon(binary_cmd)
      cmd = daemon_command(binary_cmd)
      # Build environment: inherit from parent and add any custom env vars
      spawn_env = @env || {}

      if @log_output
        @stdin, @stdout, @stderr, @process_thread = Open3.popen3(spawn_env, *cmd)
        @pid = @process_thread.pid
        @stdout_thread = start_drain_thread(@stdout)
        @stderr_thread = start_drain_thread(@stderr)
      else
        @pid = Process.spawn(spawn_env, *cmd, in: File::NULL, out: File::NULL, err: File::NULL)
        @process_thread = Process.detach(@pid)
      end
    end

    def start_drain_thread(io)
      Thread.new do
        io.each_line do |line|
          if @log_output
            @log_output.puts "[rewindlyd] #{line}"
            @log_output.flush
          end
        end
      rescue IOError
        # IO closed, thread can exit
      end
    end

    def probe_readiness(uri)
      response = Net::HTTP.get_response(uri)
      return false unless response.is_a?(Net::HTTPSuccess) && (!@pid || running?)

      @setup_except_tables_supported = response[Session::SETUP_EXCEPT_TABLES_HEADER] == '1'
      true
    rescue Errno::ECONNREFUSED, Errno::EADDRNOTAVAIL
      false
    end

    def wait_for_ready(timeout)
      uri = URI.parse("#{control_plane_url}/healthz")
      delay = 0.005
      raise Timeout::Error if timeout && timeout <= 0

      Timeout.timeout(timeout) do
        loop do
          check_process_alive!
          return if probe_readiness(uri)

          sleep delay
          delay = [delay * 2, 0.1].min
        end
      end
    rescue Timeout::Error
      stop
      raise Error, "Daemon failed to start within #{timeout} seconds"
    end
  end
end
