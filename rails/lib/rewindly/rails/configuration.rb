# frozen_string_literal: true

module Rewindly
  module Rails
    class Configuration
      attr_accessor :binary, :upstream, :user, :password, :base_port, :log_level, :start_timeout, :db_type, :http_addr,
                    :external_daemon_db_type, :log_output, :search_path, :worker_id, :preload_fixtures
      attr_reader :except_tables, :passthrough, :test_mode
      attr_writer :enabled, :database

      def initialize
        @test_mode = resolve_test_mode
        initialize_connection_defaults
        # Tables to exclude from cleanup or use PK caching
        # Format: { "table_name" => { cached: true/false }, ... }
        # - cached: false (or {}) - completely exclude from cleanup
        # - cached: true - use PK caching (preserve seed data, delete test data)
        @except_tables = {}
        # Passthrough mode: skip SQL tracking for diagnostic benchmarking
        # - false: normal mode with SQL tracking
        # - true: proxy bytes without tracking or cleanup
        # When enabled, use_transactional_tests validation is skipped
        @passthrough = false
        # Load Active Record fixtures once per worker and restore only fixture
        # rows affected by each test. Opt-in because this changes Minitest's
        # non-transactional fixture lifecycle.
        @preload_fixtures = false
      end

      def enabled?
        return false if direct_tests?
        return @enabled unless @enabled.nil?

        # Auto-disable for unsupported databases (sqlite3, etc.)
        return false if effective_db_type.nil?

        defined?(::Rails) && ::Rails.respond_to?(:env) && ::Rails.env.test?
      end

      def split_tests?
        test_mode != :all
      end

      def direct_tests?
        test_mode == :direct
      end

      def proxy_tests?
        test_mode == :proxy
      end

      def include_test?(rewindly:)
        return true unless split_tests?

        proxy_tests? == !!rewindly
      end

      def passthrough=(value)
        raise ArgumentError, "passthrough must be true or false" unless [true, false].include?(value)

        @passthrough = value
      end

      def except_tables=(value)
        raise ArgumentError, "except_tables must be a Hash" unless value.is_a?(Hash)

        @except_tables = value
      end

      def database
        return @database if @database

        # In parallel tests, ActiveRecord::Base.connection_db_config has the correct
        # database name (e.g., myapp_test_0), while database_configuration still
        # returns the original name (e.g., myapp_test).
        if defined?(ActiveRecord::Base)
          begin
            db_config = ActiveRecord::Base.connection_pool.db_config
            return db_config.database if db_config
          rescue ActiveRecord::ConnectionNotEstablished
            # Connection not yet established, fall back to test_configuration
          end
        end

        test_configuration["database"]
      end

      def effective_db_type
        return @db_type if @db_type

        adapter = test_configuration["adapter"]
        case adapter
        when /postgres/
          :postgres
        when /mysql|trilogy/
          :mysql
        end
      end

      def effective_upstream
        return @upstream if @upstream

        host = test_configuration["host"] || "127.0.0.1"
        port = test_configuration["port"] || Rewindly::DBType.default_port(effective_db_type)
        "#{host}:#{port}"
      end

      def effective_user
        @user || test_configuration["username"] || ""
      end

      def effective_password
        @password || test_configuration["password"] || ""
      end

      def effective_base_port
        @base_port || Rewindly::DBType.default_proxy_port(effective_db_type)
      end

      # Returns the effective search_path for PostgreSQL cleanup queries.
      # Falls back to schema_search_path from database.yml if not explicitly set.
      def effective_search_path
        return @search_path if @search_path

        # Only auto-detect for PostgreSQL
        return nil unless effective_db_type == :postgres

        test_configuration["schema_search_path"]
      end

      def effective_worker_id
        return @worker_id if @worker_id

        ENV.fetch("TEST_ENV_NUMBER", "0").to_i
      end

      # Returns the effective log level as a string.
      # Accepts both strings ("info") and symbols (:info).
      def effective_log_level
        log_level.to_s
      end

      def to_proxy_config
        {
          db_type: effective_db_type,
          binary: binary,
          upstream: effective_upstream,
          database: database,
          user: effective_user,
          password: effective_password,
          worker_id: effective_worker_id,
          base_port: effective_base_port,
          log_level: effective_log_level,
          start_timeout: start_timeout,
          search_path: effective_search_path,
          except_tables: except_tables,
          passthrough: passthrough
        }
      end

      private

      def resolve_test_mode
        # Capture once, before Rails boots. A process keeps one connection
        # strategy throughout its lifetime; annotations only select tests.
        mode = ENV.fetch("REWINDLY_TEST_MODE", "all").to_sym
        unless %i[all direct proxy].include?(mode)
          raise ArgumentError, "REWINDLY_TEST_MODE must be all, direct, or proxy"
        end

        mode
      end

      def initialize_connection_defaults
        @binary = nil    # Auto-detect from REWINDLYD_PATH or use 'rewindlyd'
        @upstream = nil  # Auto-detect from database.yml
        @database = nil  # Auto-detect from database.yml
        @user = nil      # Auto-detect from database.yml
        @password = nil  # Auto-detect from database.yml
        @base_port = nil # Auto-detect from db_type
        @log_level = "warn"
        @start_timeout = 5
        @db_type = nil   # Auto-detect from database.yml adapter
        @enabled = nil   # Auto-detect (true in test environment)
        @http_addr = "127.0.0.1:13000"
        @log_output = nil # Set to $stderr to see daemon logs
        @search_path = nil # Auto-detect from database.yml schema_search_path (PostgreSQL only)
      end

      def test_configuration
        @test_configuration ||= if defined?(::Rails) && ::Rails.respond_to?(:configuration)
                                  ::Rails.configuration.database_configuration["test"] || {}
                                else
                                  {}
                                end
      end
    end
  end
end
