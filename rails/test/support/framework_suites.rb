# frozen_string_literal: true

require "open3"

module MinitestPreloadingSuites
  def test_mixed_minitest_restores_fixtures
    run_application("mixed", preload: true)
    assert_equal [["original"]], stored_rows
  end

  def test_mixed_minitest_restores_each_workers_fixtures
    run_application("mixed_parallel", database: database_prefix, preload: true)
    @database_names.each { |database| assert_equal [["original"]], stored_rows(database) }
  end

  def test_plain_minitest_rejects_missing_fixture_support_before_writes
    output, status = capture_application("plain", preload: true, omit_test_help: true)
    refute status.success?, output
    assert_includes output, "Rewindly::Rails::ConfigurationError"
    assert_includes output, "rails/test_help"
    assert_equal [["seed"]], stored_rows
  end

  def test_plain_minitest_restores_cached_seeds
    run_application("plain", preload: true)
    assert_equal [["seed"]], stored_rows
  end
end

module FrameworkSuites
  include MinitestPreloadingSuites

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

  def test_rails_application_with_rspec_preloading
    run_application("rspec", preload: true)
    assert_equal [["original"]], stored_rows
  end

  def test_rspec_fixture_order
    run_application("rspec_order", preload: true)
  end

  def test_rspec_preloads_only_selected_proxy_examples
    run_application("rspec", preload: true, mode: "proxy")
    assert_equal [["original"]], stored_rows
  end

  def test_rspec_cleans_committed_writes_after_a_body_failure
    output, status = capture_application("rspec_body_failure")
    assert_equal 1, status.exitstatus, output
    assert_includes output, "intentional failure after commit"
    assert_includes output, "2 examples, 1 failure"
    assert_empty stored_rows
  end

  def test_rspec_recovers_after_a_fixture_without_a_primary_key
    output, status = capture_application("rspec_failure", preload: true)
    assert_equal 1, status.exitstatus, output
    assert_includes output, "preload_fixtures requires a primary key on keyless_events"
    assert_includes output, "5 examples, 1 failure"
    assert_equal [["original"]], stored_rows
  end

  def test_rspec_restores_cached_seeds_across_fixture_changes
    run_application("rspec_seeds", preload: true)
    assert_equal [["seed"]], stored_rows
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
               username: @database_user, password: @database_password }
    # Rails 7.0 omits task-disabled connections when finding the primary database at boot.
    config[:database_tasks] = false if ActiveRecord.version >= Gem::Version.new("7.1")
    # Avoid initializing macOS Kerberos in a forked libpq client.
    config[:gssencmode] = "disable" if @db_type == :postgres
    config[:socket] = "/unused/mysql.sock" if @db_type == :mysql
    config
  end

  def run_application(suite, mode: "all", **options)
    output, status = capture_application(suite, mode: mode, **options)
    assert status.success?, output
    assert_includes output, expected_summary(suite, mode)
  end

  def capture_application(suite, database: @database_names.first, adapter: nil, preload: false, mode: "all",
                          omit_test_help: false)
    adapter ||= @db_type == :mysql ? "mysql2" : "postgresql"
    FileUtils.mkdir_p(File.join(@workdir, "config"))
    File.write(File.join(@workdir, "config", "database.yml"), "test: <%= ENV.fetch('TEST_DATABASE_JSON') %>\n")
    env = application_environment(adapter, database, preload).merge("REWINDLY_TEST_MODE" => mode)
    env["OMIT_TEST_HELP"] = omit_test_help ? "1" : nil
    Open3.capture2e(env, RbConfig.ruby, "-Ilib", "test/fixtures/application/#{suite}.rb")
  end

  def expected_summary(suite, mode)
    case suite
    when "rspec" then mode == "proxy" ? "2 examples" : "5 examples"
    when "rspec_order" then "1176 examples"
    when "rspec_seeds" then "3 examples"
    else "2 runs"
    end
  end

  def application_environment(adapter, database, preload)
    {
      "APP_ROOT" => @workdir, "DATABASE_URL" => nil, "RAILS_ENV" => "test",
      "DATABASE_PREFIX" => database_prefix,
      "TEST_DATABASE_JSON" => JSON.generate(application_database(adapter, database)),
      "HTTP_ADDR" => "127.0.0.1:#{@http_port}", "PROXY_PORT" => @base_port.to_s,
      "TEST_ENV_NUMBER" => nil, "PARALLEL_WORKERS" => nil,
      "PRELOAD" => preload ? "1" : "0", "MT_NO_PLUGINS" => "1"
    }
  end
end
