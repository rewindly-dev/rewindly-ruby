# frozen_string_literal: true

require "test_helper"
require "support/ci_acceptance"
require "fileutils"
require "json"
require "net/http"
require "open3"
require "pg"
require "rbconfig"
require "socket"
require "tmpdir"
require "uri"

# Exercises the process lifecycle owned by the Rails framework adapter. The
# parent owns one daemon while two forked workers own independent database
# sessions and proxy ports. It intentionally uses a synthetic table rather
# than an application test suite.
class ParallelDaemonLifecycleAcceptanceTest < Minitest::Test
  WORKER_COUNT = 2
  TABLE = "rewindly_process_events"
  WAIT_TIMEOUT = 10
  DATABASE_CLIENT = <<~'RUBY'
    config = JSON.parse(ARGV.fetch(0), symbolize_names: true)
    connection = PG.connect(config)
    STDOUT.sync = true
    STDIN.each_line do |line|
      request = JSON.parse(line, symbolize_names: true)
      result = connection.exec(request.fetch(:sql))
      puts JSON.generate(rows: result.to_a)
    rescue StandardError => error
      puts JSON.generate(error: "#{error.class}: #{error.message}")
    end
    connection.close
  RUBY

  def setup
    skip "set REWINDLY_RAILS_ACCEPTANCE_PARALLEL=1 to run" unless acceptance_enabled?

    @original_configuration = Rewindly::Rails.instance_variable_get(:@configuration)
    @original_daemon = Rewindly::Rails.instance_variable_get(:@daemon)
    @original_owner_pid = Rewindly::Rails.instance_variable_get(:@daemon_owner_pid)
    @original_session = Rewindly::Rails.instance_variable_get(:@session)
    @children = []
    artifact_directory = ENV["REWINDLY_RAILS_ACCEPTANCE_LOG_DIR"]
    FileUtils.mkdir_p(artifact_directory) if artifact_directory
    @workdir = Dir.mktmpdir("rewindly-rails-process-acceptance-", artifact_directory)
    @database_names = WORKER_COUNT.times.map { |worker| "rewindly_rails_#{Process.pid}_#{worker}" }

    configure_adapter
    create_worker_databases
  end

  def teardown
    return unless defined?(@workdir)

    @children.each do |pid|
      Process.kill("TERM", pid)
    rescue Errno::ESRCH
      nil
    end
    @children.each do |pid|
      Process.wait(pid)
    rescue Errno::ECHILD
      nil
    end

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

    FileUtils.touch(release_path)
    statuses = @children.to_h { |pid| [pid, Process.wait2(pid).last] }
    @children.clear

    statuses.each_value { |status| assert status.success? }
    results = WORKER_COUNT.times.map { |worker| JSON.parse(File.read(result_path(worker))) }
    assert_equal @database_names.sort, results.map { |result| result.fetch("database") }.sort
    assert_equal [@base_port, @base_port + 1], results.map { |result| result.fetch("proxy_port") }.sort
    assert(results.all? { |result| result.fetch("daemon_owner_pid") == parent_pid })
    assert(results.all? { |result| result.fetch("daemon_pid") == daemon.pid })
    assert(results.all? { |result| result.fetch("daemon_alive_after_session_close") })
    assert(results.all? { |result| result.fetch("row_count_after_cleanup").zero? })

    assert Rewindly::Rails.daemon_running?
    Rewindly::Rails.stop_daemon
    refute daemon.running?
    refute Rewindly::Rails.daemon_running?
  end

  private

  def acceptance_enabled?
    ENV["REWINDLY_RAILS_ACCEPTANCE_PARALLEL"] == "1"
  end

  def configure_adapter
    @database_uri = URI(ENV.fetch(
      "REWINDLY_RAILS_ACCEPTANCE_DATABASE_URL",
      "postgresql://rewindly:rewindly@127.0.0.1:5432/postgres"
    ))
    @database_host = @database_uri.host || "127.0.0.1"
    @database_port = @database_uri.port || 5432
    @database_user = URI.decode_www_form_component(@database_uri.user.to_s)
    @database_password = URI.decode_www_form_component(@database_uri.password.to_s)
    @admin_database = @database_uri.path.delete_prefix("/")
    @admin_database = "postgres" if @admin_database.empty?
    @http_port = available_port_range(1)
    @base_port = available_port_range(WORKER_COUNT, excluding: [@http_port])
    @log_output = File.open(File.join(@workdir, "rewindlyd.log"), "w")

    configuration = Rewindly::Rails::Configuration.new
    configuration.enabled = true
    configuration.binary = ENV.fetch("REWINDLYD_PATH")
    configuration.db_type = :postgres
    configuration.http_addr = "127.0.0.1:#{@http_port}"
    configuration.upstream = "#{@database_host}:#{@database_port}"
    configuration.user = @database_user
    configuration.password = @database_password
    configuration.database = @database_names.first
    configuration.base_port = @base_port
    configuration.log_level = :warn
    configuration.log_output = @log_output
    configuration.preload_fixtures = false

    Rewindly::Rails.instance_variable_set(:@configuration, configuration)
    Rewindly::Rails.instance_variable_set(:@daemon, nil)
    Rewindly::Rails.instance_variable_set(:@daemon_owner_pid, nil)
    Rewindly::Rails.instance_variable_set(:@session, nil)
  end

  def fork_worker(worker)
    fork do
      run_worker(worker)
    rescue StandardError => error
      File.write(result_path(worker), JSON.generate(
        error: "#{error.class}: #{error.message}",
        backtrace: error.backtrace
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

    client_input, client_output, client_error, client_thread = Open3.popen3(
      RbConfig.ruby,
      "-rpg",
      "-rjson",
      "-e",
      DATABASE_CLIENT,
      JSON.generate(
        host: "127.0.0.1",
        port: session.proxy_port,
        dbname: database,
        user: @database_user,
        password: @database_password,
        connect_timeout: WAIT_TIMEOUT
      )
    )
    database_query(client_input, client_output, "SELECT 1")
    session.setup_completed
    session.start_test("worker #{worker}")
    database_query(client_input, client_output, "INSERT INTO #{TABLE} (payload) VALUES ('worker #{worker}')")
    FileUtils.touch(ready_path(worker))
    wait_until("parent release") { File.exist?(release_path) }

    session.end_test
    row_count = database_query(client_input, client_output, "SELECT COUNT(*) AS count FROM #{TABLE}")
      .fetch("rows").fetch(0).fetch("count").to_i
    daemon_pid = Rewindly::Rails.daemon.pid
    daemon_owner_pid = Rewindly::Rails.instance_variable_get(:@daemon_owner_pid)
    proxy_port = session.proxy_port
    client_input.close
    client_thread.join(WAIT_TIMEOUT)
    raise "database client did not exit" if client_thread.alive?
    raise client_error.read unless client_thread.value.success?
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
  ensure
    client_input&.close unless client_input&.closed?
    client_output&.close
    client_error&.close
    client_thread&.kill if client_thread&.alive?
  end

  def database_query(input, output, sql)
    input.puts(JSON.generate(sql: sql))
    input.flush
    response = JSON.parse(output.gets || raise("database client exited"))
    raise response.fetch("error") if response.key?("error")

    response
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

  def create_worker_databases
    admin_connection do |connection|
      @database_names.each do |database|
        quoted = PG::Connection.quote_ident(database)
        connection.exec("DROP DATABASE IF EXISTS #{quoted}")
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

  def admin_connection(&block)
    database_connection(@admin_database, &block)
  end

  def database_connection(database)
    connection = PG.connect(
      host: @database_host,
      port: @database_port,
      dbname: database,
      user: @database_user,
      password: @database_password
    )
    yield connection
  ensure
    connection&.close
  end

  def available_port_range(count, excluding: [])
    (18_000..29_000).each do |base|
      ports = count.times.map { |offset| base + offset }
      next unless (ports & excluding).empty?

      servers = ports.map { |port| TCPServer.new("127.0.0.1", port) }
      return base
    rescue Errno::EADDRINUSE
      next
    ensure
      servers&.each(&:close)
    end
    raise "no available local port range"
  end

  def ready_path(worker)
    File.join(@workdir, "worker-#{worker}.ready")
  end

  def result_path(worker)
    File.join(@workdir, "worker-#{worker}.json")
  end

  def release_path
    File.join(@workdir, "release")
  end
end
