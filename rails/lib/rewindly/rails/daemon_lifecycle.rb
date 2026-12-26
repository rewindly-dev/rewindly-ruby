# frozen_string_literal: true

module Rewindly
  module Rails
    module DaemonLifecycle
      # Starts the shared daemon without creating a database session. Minitest
      # calls this before process workers are forked so daemon ownership stays
      # in the parent process for the full suite lifetime.
      def start_daemon
        return unless configuration.enabled?
        return if daemon_running?

        @daemon = build_daemon.start(wait_timeout: configuration.start_timeout)
        @daemon_owner_pid = Process.pid
        @daemon_db_type = configuration.effective_db_type
        @setup_except_tables = @daemon.respond_to?(:setup_except_tables_supported) &&
                               @daemon.setup_except_tables_supported
        @daemon
      end

      # Check if daemon is already running
      def daemon_running?
        uri = URI.parse("http://#{configuration.http_addr}/healthz")
        response = Net::HTTP.get_response(uri)
        return false unless response.is_a?(Net::HTTPSuccess)

        validate_daemon_type!(response["rewindly-db-type"])
        @setup_except_tables = defined?(Rewindly::Session::SETUP_EXCEPT_TABLES_HEADER) &&
                               response[Rewindly::Session::SETUP_EXCEPT_TABLES_HEADER] == "1"
        true
      rescue Errno::ECONNREFUSED, Errno::EADDRNOTAVAIL, SocketError
        false
      end

      def owns_daemon?
        @daemon_owner_pid == Process.pid
      end

      # Stops the daemon only from the process that started it.
      def stop_daemon
        daemon = @daemon
        owned = owns_daemon?
        @daemon = nil
        @daemon_owner_pid = nil
        @daemon_db_type = nil
        daemon&.stop if owned
      end

      private

      def validate_daemon_type!(advertised)
        expected = configuration.effective_db_type
        return unless expected

        actual = advertised || legacy_daemon_type
        return if actual.to_s == expected.to_s

        raise ConfigurationError,
              "Expected #{expected} at #{configuration.http_addr}, got #{actual || 'unknown database type'}. " \
              "Use a separate http_addr or start a matching rewindlyd."
      end

      def legacy_daemon_type
        if @daemon && @daemon.control_plane_url == "http://#{configuration.http_addr}" && @daemon.running?
          @daemon_db_type
        else
          configuration.external_daemon_db_type
        end
      end

      def build_daemon
        daemon_env = {}
        daemon_env["REWINDLY_BENCH"] = ENV["REWINDLY_BENCH"] if ENV["REWINDLY_BENCH"]

        Rewindly::Daemon.new(
          binary: configuration.binary,
          http_addr: configuration.http_addr,
          log_level: configuration.effective_log_level,
          db_type: configuration.effective_db_type.to_s,
          log_output: configuration.log_output,
          env: daemon_env.empty? ? nil : daemon_env
        )
      end
    end
    private_constant :DaemonLifecycle
  end
end
