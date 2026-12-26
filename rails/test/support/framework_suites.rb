# frozen_string_literal: true

require "open3"

module FrameworkSuites
  def test_rails_parallelize_closes_both_worker_sessions
    run_application("parallel", database: database_prefix)
    workers = @database_names.each_index.map do |worker|
      pid = File.read(File.join(@workdir, "ready-#{worker}"))
      teardown = JSON.parse(File.read(File.join(@workdir, "teardown-#{worker}")))
      assert_equal [Integer(pid), true, "404"], teardown, "worker #{worker} must close its session before exit"
      assert_empty stored_rows(@database_names.fetch(worker))
      pid
    end
    assert_equal 2, workers.uniq.size
  end

  def test_an_independent_application_reuses_the_daemon
    daemon = Rewindly::Rails.start_daemon
    health = Net::HTTP.get_response(URI("#{daemon.control_plane_url}/healthz"))
    assert_equal @db_type.to_s, health["rewindly-db-type"]
    run_application("minitest")
    assert daemon.running?
    assert_empty stored_rows
    assert_equal "404", Net::HTTP.get_response(URI("#{daemon.control_plane_url}/sessions/#{@base_port}")).code
  end

  def test_rails_application_with_rspec_fixtures
    run_application("rspec")
    assert_empty stored_rows
  end

  private

  def database_prefix
    @database_names.first.delete_suffix("_0")
  end

  def stored_rows(database = @database_names.first)
    database_connection(database) { |connection| query(connection, "SELECT payload FROM #{WorkerSettings::TABLE}") }
  end

  def application_database(adapter, database)
    config = { adapter: adapter, database: database, host: @database_host, port: @database_port,
               username: @database_user, password: @database_password, database_tasks: false }
    # Avoid initializing macOS Kerberos in a forked libpq client.
    config[:gssencmode] = "disable" if @db_type == :postgres
    config[:socket] = "/unused/mysql.sock" if @db_type == :mysql
    config
  end

  def run_application(suite, database: @database_names.first, adapter: nil, preload: false)
    adapter ||= @db_type == :mysql ? "mysql2" : "postgresql"
    FileUtils.mkdir_p(File.join(@workdir, "config"))
    File.write(File.join(@workdir, "config", "database.yml"), "test: <%= ENV.fetch('TEST_DATABASE_JSON') %>\n")
    env = application_environment(adapter, database, preload)
    output, status = Open3.capture2e(env, RbConfig.ruby, "-Ilib", "test/fixtures/application/#{suite}.rb")
    assert status.success?, output
    assert_includes output, suite == "rspec" ? "4 examples" : "2 runs"
  end

  def application_environment(adapter, database, preload)
    {
      "APP_ROOT" => @workdir, "DATABASE_URL" => nil, "RAILS_ENV" => "test", "REWINDLY_TEST_MODE" => "all",
      "DATABASE_PREFIX" => database_prefix,
      "TEST_DATABASE_JSON" => JSON.generate(application_database(adapter, database)),
      "HTTP_ADDR" => "127.0.0.1:#{@http_port}", "PROXY_PORT" => @base_port.to_s,
      "TEST_ENV_NUMBER" => nil, "PARALLEL_WORKERS" => nil,
      "PRELOAD" => preload ? "1" : "0", "MT_NO_PLUGINS" => "1"
    }
  end
end
