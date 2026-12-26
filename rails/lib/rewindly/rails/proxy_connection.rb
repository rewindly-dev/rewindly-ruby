# frozen_string_literal: true

module Rewindly
  module Rails
    module ProxyConnection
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

      def reconnect_active_record
        return unless @session
        return unless defined?(ActiveRecord::Base)

        # Get current database name before disconnecting
        # In parallel tests, this is the worker-specific name (e.g., myapp_test_0)
        current_db_config = ActiveRecord::Base.connection_pool.db_config
        current_database = current_db_config.database

        # Disconnect existing connections
        ActiveRecord::Base.connection_pool.disconnect!

        # Establish new connection through proxy
        ActiveRecord::Base.establish_connection(proxy_database_config(current_database))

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
          return if %w[connected testing].include?(status[:state])

          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          if remaining <= 0
            raise Rewindly::SessionError, "Timeout waiting for proxy connection (state: #{status[:state]})"
          end

          sleep [delay, remaining].min
          delay = [delay * 2, 0.1].min
        end
      end

      private

      def proxy_database_config(current_database)
        test_config = ::Rails.configuration.database_configuration["test"].dup
        test_config["database"] = current_database
        test_config["host"] = "127.0.0.1"
        test_config["port"] = @session.proxy_port
        test_config.delete("socket")

        test_config
      end
    end
    private_constant :ProxyConnection
  end
end
