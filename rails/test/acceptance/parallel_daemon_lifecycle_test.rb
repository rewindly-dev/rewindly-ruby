# frozen_string_literal: true

require "test_helper"
require "support/ci_acceptance"
require "support/framework_suites"
require "fileutils"
require "json"
require "net/http"
require "pg"
require "trilogy"
require "securerandom"
require "socket"
require "tmpdir"
require "uri"

module WorkerSettings
  WORKER_COUNT = 2
  TABLE = "rewindly_process_events"
  WAIT_TIMEOUT = 10

  private

  def available_port_range(count, excluding: [])
    (18_000..29_000).each do |base|
      ports = count.times.map { |offset| base + offset }
      next if ports.intersect?(excluding)

      servers = ports.map { |port| TCPServer.new("127.0.0.1", port) }
      return base
    rescue Errno::EADDRINUSE
      next
    ensure
      servers&.each(&:close)
    end
    raise "no available local port range"
  end
end

module PostgreSQLWorkerDatabase
  include WorkerSettings

  private

  def database_uri
    URI(ENV.fetch(
          "REWINDLY_RAILS_ACCEPTANCE_DATABASE_URL",
          "postgresql://rewindly:rewindly@127.0.0.1:5432/postgres"
        ))
  end

  def query(client, sql)
    client.exec(sql).values
  end

  def create_worker_databases
    admin_connection do |connection|
      @database_names.each do |database|
        quoted = PG::Connection.quote_ident(database)
        connection.exec("CREATE DATABASE #{quoted}")
      end
    end
    @database_names.each do |database|
      database_connection(database) do |connection|
        connection.exec("CREATE TABLE #{TABLE} (id BIGSERIAL PRIMARY KEY, payload TEXT NOT NULL)")
      end
    end
  end

  def drop_worker_databases
    return unless defined?(@database_names) && @database_names

    admin_connection do |connection|
      @database_names.each do |database|
        quoted_literal = connection.escape_literal(database)
        connection.exec(<<~SQL)
          SELECT pg_terminate_backend(pid)
          FROM pg_stat_activity
          WHERE datname = #{quoted_literal} AND pid <> pg_backend_pid()
        SQL
        connection.exec("DROP DATABASE IF EXISTS #{PG::Connection.quote_ident(database)}")
      end
    end
  rescue PG::Error
    nil
  end

  def admin_connection(&)
    database_connection(@admin_database, &)
  end

  def database_connection(database, host = @database_host, port = @database_port)
    connection = PG.connect(host: host, port: port, dbname: database, user: @database_user,
                            password: @database_password, connect_timeout: WAIT_TIMEOUT)
    yield connection
  ensure
    connection&.close
  end
end

module WorkerProcesses
  include WorkerSettings

  private

  def fork_writer(session)
    fork do
      inherited_http = session.instance_variable_get(:@http)
      raise "expected active parent session" unless session.status.fetch(:state) == "testing"
      raise "reused parent HTTP connection" if session.instance_variable_get(:@http).equal?(inherited_http)

      # Only the control-plane session is inherited. Open a fresh DB socket.
      with_database_client(session) do |client|
        query(client, "INSERT INTO #{TABLE} (payload) VALUES ('child')")
      end
      exit! 0
    rescue StandardError => e
      warn e.full_message
      exit! 1
    end
  end

  def fork_worker(worker)
    fork do
      run_worker(worker)
    rescue StandardError => e
      File.write(result_path(worker), JSON.generate(
                                        error: "#{e.class}: #{e.message}",
                                        backtrace: e.backtrace
                                      ))
      exit! 1
    end
  end

  def run_worker(worker)
    database = @database_names.fetch(worker)
    Rewindly::Rails.configuration.worker_id = worker
    Rewindly::Rails.configuration.database = database
    Rewindly::Rails.start
    session = Rewindly::Rails.session

    row_count = exercise_worker_session(worker, session)
    daemon_pid = Rewindly::Rails.daemon.pid
    daemon_owner_pid = Rewindly::Rails.instance_variable_get(:@daemon_owner_pid)
    proxy_port = session.proxy_port
    Rewindly::Rails.stop_session

    File.write(result_path(worker), JSON.generate(
                                      database: database,
                                      proxy_port: proxy_port,
                                      daemon_pid: daemon_pid,
                                      daemon_owner_pid: daemon_owner_pid,
                                      daemon_alive_after_session_close: Rewindly::Rails.daemon_running?,
                                      row_count_after_cleanup: row_count
                                    ))
    exit! 0
  end

  def exercise_worker_session(worker, session)
    with_database_client(session) do |client|
      query(client, "SELECT 1")
      session.setup_completed
      session.start_test("worker #{worker}")
      query(client, "INSERT INTO #{TABLE} (payload) VALUES ('worker #{worker}')")
      FileUtils.touch(ready_path(worker))
      wait_until("parent release") { File.exist?(release_path(worker)) }

      session.end_test
      query(client, "SELECT COUNT(*) AS count FROM #{TABLE}")
        .fetch(0).fetch(0).to_i
    end
  end

  def with_database_client(session, &)
    database_connection(session.config.fetch(:database), "127.0.0.1", session.proxy_port, &)
  end

  def wait_for_workers_to_be_ready
    wait_until("both workers") do
      WORKER_COUNT.times.all? { |worker| File.exist?(ready_path(worker)) }
    end
  end

  def session_states
    WORKER_COUNT.times.map do |worker|
      uri = URI("http://127.0.0.1:#{@http_port}/sessions/#{@base_port + worker}")
      response = Net::HTTP.get_response(uri)
      assert_kind_of Net::HTTPSuccess, response
      JSON.parse(response.body).fetch("state")
    end
  end

  def wait_until(description)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + WAIT_TIMEOUT
    until yield
      raise "timed out waiting for #{description}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

      sleep 0.02
    end
  end

  def ready_path(worker)
    File.join(@workdir, "worker-#{worker}.ready")
  end

  def result_path(worker)
    File.join(@workdir, "worker-#{worker}.json")
  end

  def release_path(worker)
    File.join(@workdir, "release-#{worker}")
  end
end

module SQLBoundaryTests
  include WorkerSettings

  def test_two_writers_share_cleanup
    database_connection(@database_names.first) do |db|
      query(db, "CREATE TABLE second_events (payload TEXT NOT NULL)")
    end
    with_ready_session do |session, first|
      session.with_test("two writers") do
        write_on_both_connections(session, first)
        assert_equal [["first"]], stored_rows
        assert_equal [["second"]], second_events
      end
      assert_empty stored_rows
      assert_empty second_events
    end
  end

  def test_rollback_alone_needs_no_restoration
    with_ready_session do |session, client|
      session.start_test("rollback only")
      query(client, "BEGIN")
      query(client, "INSERT INTO #{TABLE} (payload) VALUES ('rollback')")
      assert_equal [["rollback"]], query(client, "SELECT payload FROM #{TABLE}")
      query(client, "ROLLBACK")
      assert_empty stored_rows
      assert_equal({ restore_tables: [], restore_all_dependents: false }, session.end_test)
      assert_empty stored_rows
    end
  end

  private

  def second_events
    database_connection(@database_names.first) { |db| query(db, "SELECT payload FROM second_events") }
  end

  def with_ready_session
    Rewindly::Rails.start
    session = Rewindly::Rails.session
    with_database_client(session) do |client|
      query(client, "SELECT 1")
      session.setup_completed
      yield session, client
    end
  end

  def write_on_both_connections(session, first)
    query(first, "BEGIN")
    query(first, "INSERT INTO #{TABLE} (payload) VALUES ('first')")
    query(first, "COMMIT")
    with_database_client(session) do |second|
      query(second, "INSERT INTO second_events (payload) VALUES ('second')")
    end
  end
end

# The parent owns the daemon in both cases. Workers either create isolated
# sessions or use the proxy of a test already started in the parent.
class ParallelDaemonLifecycleAcceptanceTest < Minitest::Test
  include FrameworkSuites
  include PostgreSQLWorkerDatabase
  include SQLBoundaryTests
  include WorkerProcesses

  DB_TYPE = :postgres

  def setup
    skip "set REWINDLY_RAILS_ACCEPTANCE_PARALLEL=1 to run" unless acceptance_enabled?

    @original_configuration = Rewindly::Rails.instance_variable_get(:@configuration)
    @original_daemon = Rewindly::Rails.instance_variable_get(:@daemon)
    @original_owner_pid = Rewindly::Rails.instance_variable_get(:@daemon_owner_pid)
    @original_session = Rewindly::Rails.instance_variable_get(:@session)
    @children = []
    artifact_directory = ENV.fetch("REWINDLY_RAILS_ACCEPTANCE_LOG_DIR", nil)
    FileUtils.mkdir_p(artifact_directory) if artifact_directory
    @workdir = Dir.mktmpdir("rewindly-rails-process-acceptance-", artifact_directory)
    @db_type = self.class::DB_TYPE
    prefix = "rewindly_rails_#{SecureRandom.hex(6)}"
    @database_names = WORKER_COUNT.times.map { |worker| "#{prefix}_#{worker}" }

    configure_adapter
    create_worker_databases
  end

  def teardown
    return unless defined?(@workdir)

    signal_children
    reap_children
    Rewindly::Rails.stop
    ActiveRecord::Base.connection_pool.disconnect! if ActiveRecord::Base.connected?
    drop_worker_databases
    @log_output&.close
    FileUtils.remove_entry(@workdir) if File.exist?(@workdir) && !ENV["REWINDLY_RAILS_ACCEPTANCE_LOG_DIR"]

    Rewindly::Rails.instance_variable_set(:@configuration, @original_configuration)
    Rewindly::Rails.instance_variable_set(:@daemon, @original_daemon)
    Rewindly::Rails.instance_variable_set(:@daemon_owner_pid, @original_owner_pid)
    Rewindly::Rails.instance_variable_set(:@session, @original_session)
  end

  def test_parent_owns_daemon_until_both_forked_workers_finish
    parent_pid = Process.pid
    daemon = Rewindly::Rails.start_daemon

    assert daemon.running?
    assert_equal parent_pid, Rewindly::Rails.instance_variable_get(:@daemon_owner_pid)

    WORKER_COUNT.times { |worker| @children << fork_worker(worker) }
    wait_for_workers_to_be_ready

    assert Rewindly::Rails.daemon_running?
    assert_equal %w[testing testing], session_states

    release_and_wait_for_workers
    assert_worker_results(parent_pid, daemon)
    assert Rewindly::Rails.daemon_running?
    Rewindly::Rails.stop_daemon
    refute daemon.running?
    refute Rewindly::Rails.daemon_running?
  end

  def test_parent_cleans_up_writes_from_child_using_inherited_session
    Rewindly::Rails.start
    session = Rewindly::Rails.session
    with_database_client(session) do |client|
      query(client, "SELECT 1")
      session.setup_completed
      session.start_test("shared proxy")
      run_child_writer(session)
      assert_equal "testing", session.status.fetch(:state)
      sql = "SELECT payload FROM #{TABLE}"
      assert_equal [["child"]], query(client, sql)
      session.end_test
      assert_empty query(client, sql)
      assert_equal "connected", session.status.fetch(:state)
    end
  end

  private

  def worker_configuration
    configuration = Rewindly::Rails::Configuration.new
    configuration.enabled = true
    configuration.binary = ENV.fetch("REWINDLYD_PATH")
    configuration.db_type = @db_type
    configuration.http_addr = "127.0.0.1:#{@http_port}"
    configuration.upstream = "#{@database_host}:#{@database_port}"
    configuration.user = @database_user
    configuration.password = @database_password
    configuration.database = @database_names.first
    configuration.base_port = @base_port
    configuration.log_level = :warn
    configuration.log_output = @log_output
    configuration.preload_fixtures = false
    configuration
  end

  def configure_database
    @database_uri = database_uri
    @database_host = @database_uri.host || "127.0.0.1"
    @database_port = @database_uri.port || Rewindly::DBType.default_port(@db_type)
    @database_user = URI.decode_www_form_component(@database_uri.user.to_s)
    @database_password = URI.decode_www_form_component(@database_uri.password.to_s)
    @admin_database = @database_uri.path.delete_prefix("/")
    @admin_database = "postgres" if @admin_database.empty?
  end

  def run_child_writer(session)
    pid = fork_writer(session)
    @children << pid
    status = nil
    wait_until("child writer") { status = Process.wait2(pid, Process::WNOHANG)&.last }
    @children.delete(pid)
    assert status.success?, status.inspect
  end

  def assert_worker_results(parent_pid, daemon)
    results = WORKER_COUNT.times.map { |worker| JSON.parse(File.read(result_path(worker))) }
    assert_equal @database_names.sort, results.map { |result| result.fetch("database") }.sort
    assert_equal [@base_port, @base_port + 1], results.map { |result| result.fetch("proxy_port") }.sort
    assert(results.all? { |result| result.fetch("daemon_owner_pid") == parent_pid })
    assert(results.all? { |result| result.fetch("daemon_pid") == daemon.pid })
    assert(results.all? { |result| result.fetch("daemon_alive_after_session_close") })
    assert(results.all? { |result| result.fetch("row_count_after_cleanup").zero? })
  end

  def release_and_wait_for_workers
    assert_equal [["worker 0"]], stored_rows(@database_names.first)
    assert_equal [["worker 1"]], stored_rows(@database_names.last)
    FileUtils.touch(release_path(0))
    wait_until("first worker cleanup") { File.exist?(result_path(0)) }
    assert_empty stored_rows(@database_names.first)
    assert_equal [["worker 1"]], stored_rows(@database_names.last)
    FileUtils.touch(release_path(1))
    statuses = @children.to_h { |pid| [pid, Process.wait2(pid).last] }
    @children.clear

    statuses.each_value { |status| assert status.success? }
  end

  def reap_children
    @children.each do |pid|
      Process.wait(pid)
    rescue Errno::ECHILD
      nil
    end
  end

  def signal_children
    @children.each do |pid|
      Process.kill("TERM", pid)
    rescue Errno::ESRCH
      nil
    end
  end

  def acceptance_enabled?
    ENV["REWINDLY_RAILS_ACCEPTANCE_PARALLEL"] == "1"
  end

  def configure_adapter
    configure_database
    @http_port = available_port_range(1)
    @base_port = available_port_range(WORKER_COUNT, excluding: [@http_port])
    @log_output = File.open(File.join(@workdir, "rewindlyd.log"), "w")

    configuration = worker_configuration
    Rewindly::Rails.instance_variable_set(:@configuration, configuration)
    Rewindly::Rails.instance_variable_set(:@daemon, nil)
    Rewindly::Rails.instance_variable_set(:@daemon_owner_pid, nil)
    Rewindly::Rails.instance_variable_set(:@session, nil)
  end
end

class MySQLParallelDaemonLifecycleAcceptanceTest < ParallelDaemonLifecycleAcceptanceTest
  DB_TYPE = :mysql

  %w[mysql2 trilogy].each do |adapter|
    define_method("test_#{adapter}_default_minitest") do
      run_application("minitest", adapter: adapter)
      assert_empty stored_rows
    end

    define_method("test_#{adapter}_preloaded_fixtures") do
      run_application("minitest", adapter: adapter, preload: true)
      assert_equal [["original"]], stored_rows
    end
  end

  def test_trilogy_rspec_fixtures
    run_application("rspec", adapter: "trilogy")
    assert_empty stored_rows
  end

  def test_trilogy_rspec_preloading
    run_application("rspec", adapter: "trilogy", preload: true)
    assert_equal [["original"]], stored_rows
  end

  def test_restores_mysql_generated_columns
    ActiveRecord::Base.establish_connection(
      adapter: "trilogy", host: @database_host, port: @database_port, database: @database_names.first,
      username: @database_user, password: @database_password
    )
    db = ActiveRecord::Base.connection
    db.execute("ALTER TABLE #{TABLE} ADD size INT GENERATED ALWAYS AS (length(payload)) STORED")
    db.execute("INSERT INTO #{TABLE} (payload) VALUES ('baseline')")
    lifecycle = Rewindly::Rails::FixtureLifecycle
    lifecycle.instance_variable_set(:@baseline_tables, [TABLE])
    lifecycle.send(:capture_baseline!)
    db.execute("DELETE FROM #{TABLE}")
    lifecycle.restore!([TABLE])
    assert_equal [["baseline", 8]], db.select_rows("SELECT payload, size FROM #{TABLE}")
  end

  private

  def database_uri
    URI(ENV.fetch("REWINDLY_RAILS_ACCEPTANCE_MYSQL_URL"))
  end

  def acceptance_enabled?
    skip "set REWINDLY_RAILS_ACCEPTANCE_MYSQL_URL to run" unless ENV.key?("REWINDLY_RAILS_ACCEPTANCE_MYSQL_URL")

    super
  end

  def query(client, sql)
    client.query(sql).rows
  end

  def database_connection(database, host = @database_host, port = @database_port)
    connection = Trilogy.new(host: host, port: port, database: database, username: @database_user,
                             password: @database_password, connect_timeout: WAIT_TIMEOUT)
    yield connection
  ensure
    connection&.close
  end

  def create_worker_databases
    admin_connection do |connection|
      @database_names.each do |database|
        connection.query("CREATE DATABASE #{database}")
        connection.query(
          "CREATE TABLE #{database}.#{TABLE} (id BIGINT AUTO_INCREMENT PRIMARY KEY, payload TEXT NOT NULL)"
        )
      end
    end
  end

  def drop_worker_databases
    admin_connection do |connection|
      @database_names.each { |database| connection.query("DROP DATABASE IF EXISTS #{database}") }
    end
  end
end
