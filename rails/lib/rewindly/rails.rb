# frozen_string_literal: true

require "rewindly"
require_relative "rails/version"
require_relative "rails/configuration"
require_relative "rails/fixture_lifecycle"

module Rewindly
  module Rails
    class ConfigurationError < StandardError; end

    class << self
      attr_reader :daemon, :session

      def configuration
        @configuration ||= Configuration.new
      end

      def configure
        yield(configuration)
      end

      # Use in test helpers so the direct partition uses Rails transactions
      # and the proxy partition lets Rewindly perform cleanup.
      def transactional_tests?
        !configuration.enabled? || configuration.passthrough
      end

      # Starts the rewindlyd daemon and creates a session
      # In parallel test environments, daemon may already be running (started by parent process)
      def start
        return if @session
        return unless configuration.enabled?

        FixtureLifecycle.prepare! if FixtureLifecycle.enabled?
        start_daemon

        control_plane_url = "http://#{configuration.http_addr}"

        # Create a session (each worker creates its own session with a unique port)
        begin
          session_config = {
            db_type: configuration.effective_db_type,
            control_plane: control_plane_url,
            upstream: configuration.effective_upstream,
            database: configuration.database,
            user: configuration.effective_user,
            password: configuration.effective_password,
            worker_id: configuration.effective_worker_id,
            base_port: configuration.effective_base_port,
            search_path: configuration.effective_search_path,
            except_tables: configuration.except_tables,
            passthrough: configuration.passthrough
          }

          @session = Rewindly::Session.new(session_config).create
        rescue StandardError
          stop_daemon if @daemon_owner_pid == Process.pid
          raise
        end
      end

      # Starts the shared daemon without creating a database session. Minitest
      # calls this before process workers are forked so daemon ownership stays
      # in the parent process for the full suite lifetime.
      def start_daemon
        return unless configuration.enabled?
        return if daemon_running?

        daemon_env = {}
        daemon_env['REWINDLY_BENCH'] = ENV['REWINDLY_BENCH'] if ENV['REWINDLY_BENCH']

        @daemon = Rewindly::Daemon.new(
          binary: configuration.binary,
          http_addr: configuration.http_addr,
          log_level: configuration.effective_log_level,
          db_type: configuration.effective_db_type.to_s,
          log_output: configuration.log_output,
          env: daemon_env.empty? ? nil : daemon_env
        ).start(wait_timeout: configuration.start_timeout)
        @daemon_owner_pid = Process.pid
        @daemon
      end

      # Check if daemon is already running
      def daemon_running?
        uri = URI.parse("http://#{configuration.http_addr}/healthz")
        response = Net::HTTP.get_response(uri)
        response.is_a?(Net::HTTPSuccess)
      rescue Errno::ECONNREFUSED, Errno::EADDRNOTAVAIL, SocketError
        false
      end

      # Closes the current worker's session without stopping the shared daemon.
      def stop_session
        # Disconnect ActiveRecord first to avoid "Session not found" errors
        # when the proxy tries to mark the connection after session deletion
        if defined?(ActiveRecord::Base)
          begin
            ActiveRecord::Base.connection_pool.disconnect!
          rescue ActiveRecord::ConnectionNotEstablished
            # The framework adapter can own a daemon/session before Active
            # Record has established its first lazy connection.
          end
        end

        @session&.close rescue nil
        @session = nil
        @setup_completed_session = nil
        FixtureLifecycle.reset!
      end

      # Stops the daemon only from the process that started it.
      def stop_daemon
        daemon = @daemon
        owner_pid = @daemon_owner_pid
        @daemon = nil
        @daemon_owner_pid = nil
        daemon&.stop if owner_pid == Process.pid
      end

      # Closes the local session and, when called by its owner, the daemon.
      def stop
        stop_session
        stop_daemon
      end

      # Sets up the session and executes the provided block for seed data.
      # This must be called before running tests.
      #
      # @example Basic usage with seed data
      #   Rewindly::Rails.setup do
      #     SeedDo.seed!
      #   end
      #
      # @example In parallel tests (test/test_helper.rb)
      #   parallelize_setup do |worker|
      #     Rewindly::Rails.setup do
      #       SeedDo.seed!
      #     end
      #   end
      #
      # @yield Block containing seed data setup code
      # @return [void]
      # @raise [Rewindly::SessionError] if setup fails
      def setup
        if configuration.enabled?
          start unless @session
          reconnect_active_record

          # Execute the setup block (seed data, etc.)
          yield if block_given?

          # Passthrough sessions do not track tables or perform cleanup, so
          # building a PK cache cannot affect their behavior.
          setup_completed unless configuration.passthrough || FixtureLifecycle.setup_deferred?
        else
          # When disabled, just run the setup block for seeding
          yield if block_given?
        end
      end

      # Framework hooks also complete setup after the first fixture load.
      # Remember the session so ordinary tests add no extra lifecycle calls.
      def setup_completed
        return unless @session
        return if configuration.passthrough

        @session.setup_completed
        @setup_completed_session = @session
      end

      # Validates that transactional tests are disabled
      # Rewindly handles test isolation by tracking and cleaning up modified tables,
      # which conflicts with Rails' transactional tests mechanism.
      #
      # In passthrough mode, SQL tracking is disabled, so transactional tests
      # can be used for cleanup instead.
      #
      # @param framework [Symbol] :rspec or :minitest
      # @raise [ConfigurationError] if transactional tests are enabled (unless passthrough mode)
      def validate_transactional_tests!(framework)
        # Skip validation in passthrough mode (SQL tracking disabled)
        return if configuration.passthrough

        transactional_enabled = case framework
        when :rspec
          defined?(RSpec) && RSpec.configuration.use_transactional_fixtures
        when :minitest
          defined?(ActiveSupport::TestCase) && ActiveSupport::TestCase.use_transactional_tests
        else
          false
        end

        return unless transactional_enabled

        raise ConfigurationError, <<~MESSAGE
          use_transactional_tests (or use_transactional_fixtures) must be disabled when using Rewindly.

          Rewindly handles test isolation by tracking and cleaning up modified tables,
          which conflicts with Rails' transactional tests mechanism.

          Add this to your test configuration:

            #{framework == :rspec ? "config.use_transactional_fixtures = false" : "self.use_transactional_tests = false"}

        MESSAGE
      end

      # Starts tracking for a test
      def start_test(test_name)
        return unless @session
        return if configuration.passthrough

        if configuration.proxy_tests? && !FixtureLifecycle.setup_deferred? &&
            !@setup_completed_session.equal?(@session)
          setup_completed
        end

        @session.start_test(test_name)
      rescue Rewindly::SessionError => error
        # The start endpoint already validates that the proxy has a live DB
        # connection. Avoid two status polls on every healthy test and recover
        # only when the endpoint reports a failed precondition.
        raise unless error.respond_to?(:status) && error.status == 412

        reconnect_active_record
        @session.start_test(test_name)
      end

      # Ensures a database connection exists through the proxy
      def ensure_connected
        return unless @session
        return unless defined?(ActiveRecord::Base)

        # First check proxy state - if pending, we need to reconnect
        status = @session.status
        if status[:state] == "pending"
          reconnect_active_record
          return
        end

        # Check if we have an active connection
        unless ActiveRecord::Base.connection_pool.connected?
          # Re-establish connection if needed
          ActiveRecord::Base.connection.execute("SELECT 1")
        end

        # Wait for proxy to recognize connection
        wait_for_connected(timeout: 5)
      rescue ActiveRecord::ConnectionNotEstablished, ActiveRecord::StatementInvalid
        # Connection was lost, re-establish
        reconnect_active_record
      end

      # Ends the current test, performs cleanup, and returns restoration metadata.
      def end_test
        return unless @session
        return if configuration.passthrough

        @session.end_test
      end

      # Returns the proxy port for database connections
      def proxy_port
        @session&.proxy_port
      end

      def reconnect_active_record
        return unless @session
        return unless defined?(ActiveRecord::Base)

        # Get current database name before disconnecting
        # In parallel tests, this is the worker-specific name (e.g., myapp_test_0)
        current_db_config = ActiveRecord::Base.connection_pool.db_config
        current_database = current_db_config.database

        # Disconnect existing connections
        ActiveRecord::Base.connection_pool.disconnect!

        # Build connection config for proxy
        # Use the current database name (worker-specific in parallel tests)
        test_config = ::Rails.configuration.database_configuration["test"].dup
        test_config["database"] = current_database
        test_config["host"] = "127.0.0.1"
        test_config["port"] = @session.proxy_port
        test_config.delete("socket")

        # Establish new connection through proxy
        ActiveRecord::Base.establish_connection(test_config)

        # Force connection to be opened immediately (ActiveRecord is lazy)
        # This ensures the proxy sees a connection before tests start
        ActiveRecord::Base.connection.execute("SELECT 1")

        # Wait for the proxy to recognize the connection
        wait_for_connected
      end

      def wait_for_connected(timeout: 5)
        return unless @session

        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
        delay = 0.005
        loop do
          status = @session.status
          return if status[:state] == "connected" || status[:state] == "testing"

          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          if remaining <= 0
            raise Rewindly::SessionError, "Timeout waiting for proxy connection (state: #{status[:state]})"
          end

          sleep [delay, remaining].min
          delay = [delay * 2, 0.1].min
        end
      end

    end
  end
end

# Load Railtie if Rails is available
require_relative "rails/railtie" if defined?(::Rails::Railtie)
