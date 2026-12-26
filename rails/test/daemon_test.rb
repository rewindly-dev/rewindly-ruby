# frozen_string_literal: true

require "test_helper"
require "socket"

class DaemonRunningTest < Minitest::Test
  def setup
    @original_http_addr = Rewindly::Rails.configuration.http_addr
    @server = nil
    @server_thread = nil
  end

  def teardown
    Rewindly::Rails.configuration.http_addr = @original_http_addr
    stop_mock_server
  end

  def test_daemon_running_returns_false_when_no_server
    # Use a port that's not listening
    Rewindly::Rails.configuration.http_addr = "127.0.0.1:19999"

    refute Rewindly::Rails.daemon_running?
  end

  def test_daemon_running_returns_true_when_server_responds
    # Start a mock server that responds to /healthz with 200
    start_mock_server(19_998, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
    Rewindly::Rails.configuration.http_addr = "127.0.0.1:19998"

    assert Rewindly::Rails.daemon_running?
  end

  def test_refuses_a_different_engine_before_creating_a_session
    with_existing_daemon("mysql") do |config|
      config.external_daemon_db_type = :postgres
      error = assert_raises(Rewindly::Rails::ConfigurationError) { Rewindly::Rails.start_daemon }
      assert_includes error.message, "mysql"
      assert_includes error.message, "postgres"
      assert_includes error.message, config.http_addr
    end
  end

  def test_reuses_a_matching_engine
    with_existing_daemon("postgres") { assert Rewindly::Rails.daemon_running? }
  end

  def test_unknown_external_engine_requires_explicit_configuration
    with_existing_daemon(nil) do |config|
      assert_raises(Rewindly::Rails::ConfigurationError) { Rewindly::Rails.daemon_running? }
      config.external_daemon_db_type = :postgres
      assert Rewindly::Rails.daemon_running?
    end
  end

  def test_daemon_running_returns_false_when_server_returns_error
    # Start a mock server that returns 500
    start_mock_server(19_997, "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 5\r\n\r\nerror")
    Rewindly::Rails.configuration.http_addr = "127.0.0.1:19997"

    refute Rewindly::Rails.daemon_running?
  end

  private

  def with_existing_daemon(engine)
    header = "Rewindly-Db-Type: #{engine}\r\n" if engine
    start_mock_server(0, "HTTP/1.1 200 OK\r\n#{header}Content-Length: 2\r\n\r\nok")
    config = Rewindly::Rails::Configuration.new
    config.enabled = true
    config.db_type = :postgres
    config.http_addr = "127.0.0.1:#{@server.addr[1]}"
    Rewindly::Rails.stub(:configuration, config) { yield config }
  end

  def start_mock_server(port, response)
    @server = TCPServer.new("127.0.0.1", port)
    @server_thread = Thread.new do
      loop do
        client = begin
          @server.accept
        rescue StandardError
          break
        end
        client.gets # Read request
        client.print response
        client.close
      end
    end
    sleep 0.05 # Wait for server to start
  end

  def stop_mock_server
    @server&.close
    @server_thread&.kill
  end
end

class ParallelizeSetupTest < Minitest::Test
  def setup
    @original_worker_id = Rewindly::Rails.configuration.worker_id
  end

  def teardown
    Rewindly::Rails.configuration.worker_id = @original_worker_id
  end

  def test_parallelize_setup_sets_worker_id
    # Simulate parallelize_setup being called with worker number
    Rewindly::Rails.configuration.worker_id = 3

    assert_equal 3, Rewindly::Rails.configuration.effective_worker_id
  end

  def test_parallelize_setup_hook_is_registered
    skip "ActiveSupport::TestCase not available" unless defined?(ActiveSupport::TestCase)

    # Verify that parallelize_setup responds
    assert ActiveSupport::TestCase.respond_to?(:parallelize_setup)
  end

  def test_worker_id_affects_proxy_port
    Rewindly::Rails.configuration.worker_id = 5
    base_port = Rewindly::Rails.configuration.effective_base_port

    expected_port = base_port + 5
    actual_port = Rewindly::Rails.configuration.effective_base_port + Rewindly::Rails.configuration.effective_worker_id

    assert_equal expected_port, actual_port
  end
end

class ReconnectActiveRecordTest < Minitest::Test
  def setup
    @original_session = Rewindly::Rails.instance_variable_get(:@session)
    Rewindly::Rails.instance_variable_set(:@session, nil)
  end

  def teardown
    Rewindly::Rails.instance_variable_set(:@session, @original_session)
  end

  def test_reconnect_uses_current_database_name_from_connection_pool
    skip "ActiveRecord not available" unless defined?(ActiveRecord::Base)

    # Create a mock session with a proxy_port
    mock_session = Struct.new(:proxy_port).new(15_432)
    Rewindly::Rails.instance_variable_set(:@session, mock_session)

    captured_config = nil
    with_test_rails do
      ActiveRecord::Base.stub(:establish_connection, ->(config) { captured_config = config }) do
        reconnect_worker
      end
    end

    # Verify the database name passed to establish_connection is the worker-specific one
    assert_equal "myapp_test_3", captured_config["database"]
    assert_equal 15_432, captured_config["port"]
    assert_equal "127.0.0.1", captured_config["host"]
  end

  private

  def reconnect_worker
    pool = Object.new
    db_config = Struct.new(:database).new("myapp_test_3")
    pool.define_singleton_method(:db_config) { db_config }
    pool.define_singleton_method(:disconnect!) { nil }
    connection = Object.new
    connection.define_singleton_method(:execute) { |_sql| nil }

    ActiveRecord::Base.stub(:connection_pool, pool) do
      ActiveRecord::Base.stub(:connection, connection) do
        Rewindly::Rails.stub(:wait_for_connected, nil) { Rewindly::Rails.reconnect_active_record }
      end
    end
  end

  def with_test_rails
    original_rails = Object.const_get(:Rails) if Object.const_defined?(:Rails)
    database = { "test" => { "adapter" => "postgresql", "host" => "localhost" } }
    config = Struct.new(:database_configuration).new(database)
    rails = Module.new
    rails.define_singleton_method(:configuration) { config }
    Object.send(:remove_const, :Rails) if original_rails
    Object.const_set(:Rails, rails)
    yield
  ensure
    # Restore Rails constant
    Object.send(:remove_const, :Rails) if Object.const_defined?(:Rails)
    Object.const_set(:Rails, original_rails) if original_rails
  end
end

class StartWithExistingDaemonTest < Minitest::Test
  def setup
    @original_session = Rewindly::Rails.instance_variable_get(:@session)
    @original_daemon = Rewindly::Rails.instance_variable_get(:@daemon)
    Rewindly::Rails.instance_variable_set(:@session, nil)
    Rewindly::Rails.instance_variable_set(:@daemon, nil)
  end

  def teardown
    Rewindly::Rails.instance_variable_set(:@session, @original_session)
    Rewindly::Rails.instance_variable_set(:@daemon, @original_daemon)
  end

  def test_start_skips_if_session_already_exists
    mock_session = Object.new
    Rewindly::Rails.instance_variable_set(:@session, mock_session)

    # Should return early without doing anything
    Rewindly::Rails.start

    # Session should still be the mock
    assert_same mock_session, Rewindly::Rails.session
  end

  def test_start_skips_if_not_enabled
    Rewindly::Rails.configuration.enabled = false

    # Should return early without doing anything
    Rewindly::Rails.start

    assert_nil Rewindly::Rails.session
  ensure
    Rewindly::Rails.configuration.enabled = nil
  end
end

class DaemonOwnershipTest < Minitest::Test
  RecordingDaemon = Struct.new(:start_calls, :stop_calls) do
    def start(wait_timeout:)
      start_calls << wait_timeout
      self
    end

    def stop
      self.stop_calls += 1
    end
  end

  RecordingSession = Struct.new(:close_calls) do
    def close
      self.close_calls += 1
    end
  end

  def setup
    @original_enabled = Rewindly::Rails.configuration.instance_variable_get(:@enabled)
    @original_daemon = Rewindly::Rails.instance_variable_get(:@daemon)
    @original_owner_pid = Rewindly::Rails.instance_variable_get(:@daemon_owner_pid)
    @original_session = Rewindly::Rails.instance_variable_get(:@session)
    Rewindly::Rails.configuration.enabled = true
    Rewindly::Rails.instance_variable_set(:@daemon, nil)
    Rewindly::Rails.instance_variable_set(:@daemon_owner_pid, nil)
    Rewindly::Rails.instance_variable_set(:@session, nil)
  end

  def teardown
    Rewindly::Rails.configuration.instance_variable_set(:@enabled, @original_enabled)
    Rewindly::Rails.instance_variable_set(:@daemon, @original_daemon)
    Rewindly::Rails.instance_variable_set(:@daemon_owner_pid, @original_owner_pid)
    Rewindly::Rails.instance_variable_set(:@session, @original_session)
  end

  def test_start_daemon_records_the_owner_process
    daemon = RecordingDaemon.new([], 0)

    Rewindly::Rails.stub(:daemon_running?, false) do
      Rewindly::Daemon.stub(:new, daemon) do
        assert_same daemon, Rewindly::Rails.start_daemon
      end
    end

    assert_equal [Rewindly::Rails.configuration.start_timeout], daemon.start_calls
    assert_equal Process.pid, Rewindly::Rails.instance_variable_get(:@daemon_owner_pid)
  end

  def test_owner_process_stops_daemon
    daemon = RecordingDaemon.new([], 0)
    Rewindly::Rails.instance_variable_set(:@daemon, daemon)
    Rewindly::Rails.instance_variable_set(:@daemon_owner_pid, Process.pid)

    Rewindly::Rails.stop_daemon

    assert_equal 1, daemon.stop_calls
    assert_nil Rewindly::Rails.daemon
  end

  def test_forked_worker_does_not_stop_parent_daemon
    daemon = RecordingDaemon.new([], 0)
    Rewindly::Rails.instance_variable_set(:@daemon, daemon)
    Rewindly::Rails.instance_variable_set(:@daemon_owner_pid, Process.pid + 1)

    Rewindly::Rails.stop_daemon

    assert_equal 0, daemon.stop_calls
    assert_nil Rewindly::Rails.daemon
  end

  def test_stop_session_closes_only_the_worker_session
    daemon = RecordingDaemon.new([], 0)
    session = RecordingSession.new(0)
    Rewindly::Rails.instance_variable_set(:@daemon, daemon)
    Rewindly::Rails.instance_variable_set(:@daemon_owner_pid, Process.pid)
    Rewindly::Rails.instance_variable_set(:@session, session)
    pool = Object.new
    pool.define_singleton_method(:disconnect!) { nil }

    ActiveRecord::Base.stub(:connection_pool, pool) do
      Rewindly::Rails.stop_session
    end

    assert_equal 1, session.close_calls
    assert_equal 0, daemon.stop_calls
    assert_same daemon, Rewindly::Rails.daemon
    assert_nil Rewindly::Rails.session
  end

  def test_stop_session_closes_session_before_active_record_connects
    session = RecordingSession.new(0)
    Rewindly::Rails.instance_variable_set(:@session, session)

    ActiveRecord::Base.stub(:connection_pool, -> { raise ActiveRecord::ConnectionNotEstablished }) do
      Rewindly::Rails.stop_session
    end

    assert_equal 1, session.close_calls
    assert_nil Rewindly::Rails.session
  end
end
