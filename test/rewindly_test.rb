# frozen_string_literal: true

require 'test_helper'

class RewindlyTest < Minitest::Test
  def test_version
    refute_nil Rewindly::VERSION
  end
end

class DBTypeTest < Minitest::Test
  def test_default_port
    assert_equal 3306, Rewindly::DBType.default_port(:mysql)
    assert_equal 5432, Rewindly::DBType.default_port(:postgres)
  end

  def test_default_proxy_port
    assert_equal 13_306, Rewindly::DBType.default_proxy_port(:mysql)
    assert_equal 15_432, Rewindly::DBType.default_proxy_port(:postgres)
  end
end

class SessionConfigMySQLTest < Minitest::Test
  def test_defaults
    session = Rewindly::Session.new(db_type: :mysql, database: 'mydb', user: 'root', password: 'secret')
    assert_equal :mysql, session.config[:db_type]
    assert_equal 'http://127.0.0.1:13000', session.config[:control_plane]
    assert_equal '127.0.0.1:3306', session.config[:upstream]
    assert_equal 'mydb', session.config[:database]
    assert_equal 'root', session.config[:user]
    assert_equal 'secret', session.config[:password]
    assert_equal 13_306, session.config[:base_port]
  end

  def test_db_type_and_database_required
    assert_raises(ArgumentError) { Rewindly::Session.new }
    assert_raises(ArgumentError) { Rewindly::Session.new(db_type: :mysql) }
    assert_raises(ArgumentError) { Rewindly::Session.new(database: 'mydb') }
  end

  def test_empty_credentials_by_default
    session = Rewindly::Session.new(db_type: :mysql, database: 'mydb')
    assert_equal '', session.config[:user]
    assert_equal '', session.config[:password]
  end

  def test_proxy_port_calculation
    session = Rewindly::Session.new(db_type: :mysql, database: 'mydb', worker_id: 0)
    assert_equal 13_306, session.proxy_port

    session = Rewindly::Session.new(db_type: :mysql, database: 'mydb', worker_id: 3)
    assert_equal 13_309, session.proxy_port

    session = Rewindly::Session.new(db_type: :mysql, database: 'mydb', worker_id: 5, base_port: 14_000)
    assert_equal 14_005, session.proxy_port
  end

  def test_proxy_addr
    session = Rewindly::Session.new(db_type: :mysql, database: 'mydb', worker_id: 2)
    assert_equal '127.0.0.1:13308', session.proxy_addr
  end

  def test_connection_options
    session = Rewindly::Session.new(db_type: :mysql, user: 'root', password: 'secret', database: 'mydb', worker_id: 1)
    opts = session.connection_options
    assert_equal '127.0.0.1', opts[:host]
    assert_equal 13_307, opts[:port]
    assert_equal 'mydb', opts[:database]
  end

  def test_url_escapes_credentials_and_database
    session = Rewindly::Session.new(db_type: :mysql, database: 'test/db', user: 'a@b', password: 'a/b:c')
    assert_equal 'mysql2://a%40b:a%2Fb%3Ac@127.0.0.1:13306/test%2Fdb', session.url
    assert_equal 'mysql2://a%20b:%2B%25%23@127.0.0.1:13306/test%2Fdb', session.url(user: 'a b', password: '+%#')
  end

  def test_url
    session = Rewindly::Session.new(db_type: :mysql, user: 'root', password: 'secret', database: 'mydb', worker_id: 0)
    assert_equal 'mysql2://root:secret@127.0.0.1:13306/mydb', session.url
  end

  def test_db_type
    session = Rewindly::Session.new(db_type: :mysql, database: 'mydb')
    assert_equal :mysql, session.db_type
  end
end

class SessionConfigPostgreSQLTest < Minitest::Test
  def test_defaults
    session = Rewindly::Session.new(db_type: :postgres, database: 'mydb', user: 'postgres', password: 'secret')
    assert_equal :postgres, session.config[:db_type]
    assert_equal '127.0.0.1:5432', session.config[:upstream]
    assert_equal 'postgres', session.config[:user]
    assert_equal 'secret', session.config[:password]
    assert_equal 15_432, session.config[:base_port]
  end

  def test_proxy_port_calculation
    session = Rewindly::Session.new(db_type: :postgres, database: 'mydb', worker_id: 0)
    assert_equal 15_432, session.proxy_port

    session = Rewindly::Session.new(db_type: :postgres, database: 'mydb', worker_id: 2)
    assert_equal 15_434, session.proxy_port
  end

  def test_url
    session = Rewindly::Session.new(db_type: :postgres, user: 'postgres', password: 'secret', database: 'mydb',
                                    worker_id: 0)
    assert_equal 'postgresql://postgres:secret@127.0.0.1:15432/mydb', session.url
  end

  def test_db_type
    session = Rewindly::Session.new(db_type: :postgres, database: 'mydb')
    assert_equal :postgres, session.db_type
  end
end

class DaemonBinaryPathTest < Minitest::Test
  def setup
    @original_env = ENV.fetch('REWINDLYD_PATH', nil)
  end

  def teardown
    if @original_env
      ENV['REWINDLYD_PATH'] = @original_env
    else
      ENV.delete('REWINDLYD_PATH')
    end
  end

  def test_binary_path_returns_env_when_set
    ENV['REWINDLYD_PATH'] = '/custom/path/to/rewindlyd'
    assert_equal '/custom/path/to/rewindlyd', Rewindly::Daemon.binary_path
  end

  def test_binary_path_returns_default_when_env_not_set
    ENV.delete('REWINDLYD_PATH')
    assert_equal 'rewindlyd', Rewindly::Daemon.binary_path
  end

  def test_daemon_uses_explicit_binary_option
    daemon = Rewindly::Daemon.new(binary: '/explicit/binary')
    # Access the instance variable to verify
    assert_equal '/explicit/binary', daemon.instance_variable_get(:@binary)
  end

  def test_daemon_uses_env_when_binary_nil
    ENV['REWINDLYD_PATH'] = '/env/rewindlyd'
    daemon = Rewindly::Daemon.new(binary: nil)
    assert_nil daemon.instance_variable_get(:@binary)
    # binary_path should be used when @binary is nil
    assert_equal '/env/rewindlyd', Rewindly::Daemon.binary_path
  end
end

class SessionExceptTablesTest < Minitest::Test
  def test_except_tables_rejects_array_format
    session = Rewindly::Session.new(
      db_type: :mysql,
      database: 'mydb',
      except_tables: {}
    )
    assert_raises(ArgumentError) do
      session.send(:normalize_except_tables, %w[schema_migrations ar_internal_metadata])
    end
  end

  def test_except_tables_hash_format_with_cached_true
    session = Rewindly::Session.new(
      db_type: :mysql,
      database: 'mydb',
      except_tables: { 'locales' => { cached: true }, 'currencies' => { cached: true } }
    )
    normalized = session.send(:normalize_except_tables, session.config[:except_tables])
    assert_equal({ 'locales' => { cached: true }, 'currencies' => { cached: true } }, normalized)
  end

  def test_except_tables_hash_format_with_cached_false
    session = Rewindly::Session.new(
      db_type: :mysql,
      database: 'mydb',
      except_tables: { 'schema_migrations' => { cached: false } }
    )
    normalized = session.send(:normalize_except_tables, session.config[:except_tables])
    assert_equal({ 'schema_migrations' => { cached: false } }, normalized)
  end

  def test_except_tables_hash_format_with_empty_hash_value
    session = Rewindly::Session.new(
      db_type: :mysql,
      database: 'mydb',
      except_tables: { 'schema_migrations' => {} }
    )
    normalized = session.send(:normalize_except_tables, session.config[:except_tables])
    assert_equal({ 'schema_migrations' => { cached: false } }, normalized)
  end

  def test_except_tables_mixed_format
    session = Rewindly::Session.new(
      db_type: :mysql,
      database: 'mydb',
      except_tables: {
        'schema_migrations' => {},
        'locales' => { cached: true },
        'currencies' => { 'cached' => true }
      }
    )
    normalized = session.send(:normalize_except_tables, session.config[:except_tables])
    assert_equal(
      {
        'schema_migrations' => { cached: false },
        'locales' => { cached: true },
        'currencies' => { cached: true }
      },
      normalized
    )
  end

  def test_except_tables_nil
    session = Rewindly::Session.new(db_type: :mysql, database: 'mydb')
    normalized = session.send(:normalize_except_tables, nil)
    assert_equal({}, normalized)
  end

  def test_except_tables_empty
    session = Rewindly::Session.new(db_type: :mysql, database: 'mydb', except_tables: {})
    normalized = session.send(:normalize_except_tables, session.config[:except_tables])
    assert_equal({}, normalized)
  end
end

class SessionSearchPathTest < Minitest::Test
  def test_search_path_config
    session = Rewindly::Session.new(
      db_type: :postgres,
      database: 'mydb',
      search_path: 'core,public'
    )
    assert_equal 'core,public', session.config[:search_path]
  end

  def test_search_path_nil_by_default
    session = Rewindly::Session.new(db_type: :postgres, database: 'mydb')
    assert_nil session.config[:search_path]
  end
end

class SessionPassthroughTest < Minitest::Test
  def test_passthrough_enabled
    session = Rewindly::Session.new(
      db_type: :mysql,
      database: 'mydb',
      passthrough: true
    )
    assert_equal true, session.config[:passthrough]
  end

  def test_passthrough_rejects_non_boolean_values
    [:minimal, 'minimal'].each do |value|
      assert_raises(ArgumentError) do
        Rewindly::Session.new(
          db_type: :mysql,
          database: 'mydb',
          passthrough: value
        )
      end
    end
  end

  def test_passthrough_false_by_default
    session = Rewindly::Session.new(db_type: :mysql, database: 'mydb')
    assert_equal false, session.config[:passthrough]
  end

  def test_normalize_passthrough
    session = Rewindly::Session.new(db_type: :mysql, database: 'mydb')

    assert_equal false, session.send(:normalize_passthrough, nil)
    assert_equal false, session.send(:normalize_passthrough, false)
    assert_equal true, session.send(:normalize_passthrough, true)
    assert_raises(ArgumentError) { session.send(:normalize_passthrough, :enabled) }
    assert_raises(ArgumentError) { session.send(:normalize_passthrough, :minimal) }
    assert_raises(ArgumentError) { session.send(:normalize_passthrough, 'minimal') }
  end
end

class SessionHTTPConnectionTest < Minitest::Test
  FakeHTTP = Struct.new(
    :use_ssl,
    :open_timeout,
    :read_timeout,
    :write_timeout,
    :keep_alive_timeout,
    :start_count,
    :request_count,
    :finish_count,
    :running,
    keyword_init: true
  ) do
    def start
      self.start_count += 1
      self.running = true
      self
    end

    def started?
      running
    end

    def request(_request)
      self.request_count += 1
      Net::HTTPOK.new('1.1', '200', 'OK')
    end

    def finish
      self.finish_count += 1
      self.running = false
    end
  end

  def test_reuses_one_http_connection_for_session_requests
    session = Rewindly::Session.new(db_type: :mysql, database: 'mydb')
    http = fake_http

    new_count = with_stubbed_http(http) do
      session.send(:http_get, URI('http://127.0.0.1:13000/healthz'))
      session.send(:http_get, URI('http://127.0.0.1:13000/healthz'))
    end

    assert_equal 1, new_count
    assert_equal 1, http.start_count
    assert_equal 2, http.request_count
    assert_equal Rewindly::Session::HTTP_KEEP_ALIVE_TIMEOUT, http.keep_alive_timeout
  ensure
    session&.send(:close_http)
  end

  def test_close_finishes_persistent_http_connection
    session = Rewindly::Session.new(db_type: :mysql, database: 'mydb')
    http = fake_http

    Net::HTTP.stub(:new, http) do
      session.close
    end

    assert_equal 1, http.finish_count
    refute http.started?
  end

  private

  def fake_http
    FakeHTTP.new(start_count: 0, request_count: 0, finish_count: 0, running: false)
  end

  def with_stubbed_http(http, &)
    new_count = 0
    build_http = lambda do |_host, _port|
      new_count += 1
      http
    end
    Net::HTTP.stub(:new, build_http, &)
    new_count
  end
end
