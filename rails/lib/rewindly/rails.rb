# frozen_string_literal: true

require "rewindly"
require_relative "rails/version"
require_relative "rails/test_lifecycle"
require_relative "rails/proxy_connection"
require_relative "rails/daemon_lifecycle"
require_relative "rails/configuration"
require_relative "rails/fixture_lifecycle"

module Rewindly
  module Rails
    class ConfigurationError < StandardError; end

    extend DaemonLifecycle
    extend ProxyConnection
    extend TestLifecycle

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

        start_daemon

        control_plane_url = "http://#{configuration.http_addr}"

        # Create a session (each worker creates its own session with a unique port)
        begin
          prepare_session_fixtures
          @session = Rewindly::Session.new(worker_session_config(control_plane_url)).create
        rescue StandardError
          stop_daemon if @daemon_owner_pid == Process.pid
          raise
        end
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

        begin
          @session&.close
        rescue StandardError
          nil
        end
        @session = nil
        @setup_completed_session = nil
        FixtureLifecycle.reset!
      end

      # Closes the local session and, when called by its owner, the daemon.
      def stop
        stop_session
        stop_daemon
      end

      private

      def prepare_session_fixtures
        return unless FixtureLifecycle.enabled?

        if @setup_except_tables
          FixtureLifecycle.defer_table_discovery!
        else
          FixtureLifecycle.prepare!
        end
      end

      def worker_session_config(control_plane_url)
        config = configuration
        {
          db_type: config.effective_db_type,
          control_plane: control_plane_url,
          upstream: config.effective_upstream,
          database: config.database,
          user: config.effective_user,
          password: config.effective_password,
          worker_id: config.effective_worker_id,
          base_port: config.effective_base_port,
          search_path: config.effective_search_path,
          except_tables: config.except_tables,
          passthrough: config.passthrough
        }
      end
    end
  end
end

# Load Railtie if Rails is available
require_relative "rails/railtie" if defined?(Rails::Railtie)
