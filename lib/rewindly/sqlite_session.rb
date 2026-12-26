# frozen_string_literal: true

module Rewindly
  # SQLite shares the HTTP lifecycle but accesses a local file without a proxy.
  # Hooks belong to the caller, who owns the application's pools and workers.
  module SQLiteSession
    def setup_completed(except_tables: nil)
      return super unless sqlite?
      raise ArgumentError, 'SQLite does not support except_tables' if except_tables

      sqlite_restore_boundary { super }
    end

    def end_test
      return super unless sqlite?

      sqlite_restore_boundary { super }
    end

    def close
      config[:disconnect].call if sqlite?
      super
    end

    def connection_options(user: nil, password: nil)
      return super unless sqlite?

      { adapter: 'sqlite3', database: config[:database] }
    end

    def url(user: nil, password: nil)
      return super unless sqlite?

      "sqlite3:#{URI::RFC2396_Parser.new.escape(config[:database], %r{[^a-zA-Z0-9\-._~/]})}"
    end

    def proxy_addr
      return super unless sqlite?

      raise SessionError, 'SQLite sessions have no proxy address; use connection_options[:database]'
    end

    # The numeric API identifier is called port for compatibility with wire sessions.
    def session_id
      proxy_port
    end

    private

    def sqlite?
      config[:db_type] == DBType::SQLITE
    end

    def apply_defaults(config)
      return super unless config[:db_type] == DBType::SQLITE

      validate_sqlite_config(config)
      super.merge(
        database: File.expand_path(config[:database]), upstream: nil,
        disconnect: config[:disconnect], reconnect: config[:reconnect]
      )
    end

    def validate_sqlite_config(config)
      database = config[:database]
      unless database.is_a?(String) && !database.empty? && database != ':memory:' && !database.start_with?('file:')
        raise ArgumentError, 'SQLite database must be a file path; memory databases and URIs are unsupported'
      end

      %i[disconnect reconnect].each do |hook|
        raise ArgumentError, "SQLite requires a callable #{hook}: hook" unless config[hook].respond_to?(:call)
      end
      validate_sqlite_options(config)
    end

    def validate_sqlite_options(config)
      unsupported = %i[upstream user password search_path].any? { |key| config[key] }
      unsupported ||= config[:except_tables] && !config[:except_tables].empty?
      unsupported ||= config[:passthrough]
      return unless unsupported

      raise ArgumentError, 'SQLite snapshots do not support upstream, credentials, search_path, ' \
                           'except_tables or passthrough'
    end

    def sqlite_restore_boundary
      config[:disconnect].call
      result = yield
      # Failed cleanup leaves connections closed and the daemon test active.
      # The caller can fix the cause and retry end_test without losing baseline.
      config[:reconnect].call
      result
    end
  end

  Session.prepend(SQLiteSession)
end
