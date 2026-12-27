# frozen_string_literal: true

require "test_helper"
require "support/ci_acceptance"
require "json"
require "open3"
require "pg"
require "rbconfig"
require "socket"
require "tmpdir"
require "uri"

# Real Active Record transactions and proxy cleanup, in separate processes,
# against a temporary database. No existing application tables are touched.
class SplitConnectionAcceptanceTest < Minitest::Test
  def test_partitions_reuse_pools_and_isolate_setup_body_and_teardown_writes
    with_database { |config, connection| exercise_partitions(config, connection) }
  end

  def test_empty_seeded_proxy_suite_releases_ports_for_the_next_run
    with_database do |config, connection|
      env = suite_environment(config, *available_ports).merge("REWINDLY_TEST_MODE" => "proxy")
      %w[0 1].each do |tagged|
        output, status = Open3.capture2e(env.merge("TAGGED" => tagged), RbConfig.ruby, "-Ilib",
                                         "test/fixtures/split_connection/seeded_rspec.rb")
        assert status.success?, output
        assert_includes output, "#{tagged} example"
        assert_equal "1", connection.exec("SELECT id FROM partition_seeds").getvalue(0, 0)
      end
    end
  end

  def test_rspec_releases_resources_started_before_the_suite
    with_database do |config, _connection|
      env = suite_environment(config, *available_ports)
      %w[EARLY_SETUP EARLY_START].each do |key|
        output, status = Open3.capture2e(env.merge(key => "1"), RbConfig.ruby, "-Ilib",
                                         "test/fixtures/split_connection/seeded_rspec.rb")
        assert status.success?, output
        assert_includes output, "1 example"
      end
    end
  end

  def test_plain_rspec_tracks_writes_with_preloading_enabled
    with_database do |config, connection|
      env = suite_environment(config, *available_ports).merge("REWINDLY_SPLIT_PRELOAD" => "1")
      output, status = Open3.capture2e(env, RbConfig.ruby, "-Ilib", "test/fixtures/split_connection/default_rspec.rb")
      assert status.success?, output
      assert_includes output, "2 examples"
      assert_empty connection.exec("SELECT * FROM partition_events").values
    end
  end

  def test_preloaded_fixtures_outside_search_path
    with_database do |config, connection|
      connection.exec("CREATE SCHEMA other")
      connection.exec("CREATE TABLE public.parents (id INTEGER PRIMARY KEY)")
      connection.exec(<<~SQL)
        CREATE TABLE other.items (
          id INTEGER PRIMARY KEY, name TEXT,
          parent_id INTEGER REFERENCES public.parents(id) ON DELETE CASCADE
            DEFERRABLE INITIALLY DEFERRED
        )
      SQL
      2.times do |index|
        if index == 1
          connection.exec("CREATE TABLE public.items (LIKE other.items INCLUDING ALL)")
          connection.exec("INSERT INTO public.items VALUES (1, 'public')")
        end
        env = suite_environment(config, *available_ports).merge("REWINDLY_SPLIT_PRELOAD" => "1")
        output, status = Open3.capture2e(env, RbConfig.ruby, "-Ilib", "test/fixtures/split_connection/schema.rb")
        assert status.success?, output
        assert_equal [%w[1 original]], connection.exec("SELECT id, name FROM other.items").values
      end
      assert_equal [%w[1 public]], connection.exec("SELECT id, name FROM public.items").values
    end
  end

  %w[minitest rspec].each do |framework|
    define_method("test_default_#{framework}_without_explicit_setup") do
      with_database do |config, connection|
        http_port, proxy_port = available_ports
        env = suite_environment(config, http_port, proxy_port).merge("REWINDLY_TEST_MODE" => nil)
        suite = "test/fixtures/split_connection/default_#{framework}.rb"
        output, status = Open3.capture2e(env, RbConfig.ruby, "-Ilib", suite)
        assert status.success?, output
        assert_match(/2 (runs|examples)/, output)
        assert_equal "0", connection.exec("SELECT COUNT(*) FROM partition_events").getvalue(0, 0)
      end
    end
  end

  private

  def with_database
    skip "set REWINDLY_RAILS_ACCEPTANCE_SPLIT=1 to run" unless ENV["REWINDLY_RAILS_ACCEPTANCE_SPLIT"] == "1"

    uri = URI(ENV.fetch("REWINDLY_RAILS_ACCEPTANCE_DATABASE_URL",
                        "postgresql://postgres:postgres@127.0.0.1:5432/postgres"))
    database = "rewindly_split_#{Process.pid}_#{rand(1_000_000)}"
    config = database_config(uri, database)
    admin = admin_connection(uri, config)
    admin.exec("CREATE DATABASE #{PG::Connection.quote_ident(database)}")
    created = true
    connection = PG.connect(host: config.fetch("host"), port: config.fetch("port"),
                            user: config.fetch("username"), password: config.fetch("password"), dbname: database)
    create_tables(connection)
    yield config, connection
  ensure
    connection&.close
    admin.exec("DROP DATABASE #{PG::Connection.quote_ident(database)} WITH (FORCE)") if created
    admin&.close
  end

  def create_tables(connection)
    connection.exec("CREATE TABLE partition_events (id BIGSERIAL PRIMARY KEY, payload TEXT NOT NULL)")
    connection.exec("CREATE TABLE partition_seeds (id INTEGER PRIMARY KEY)")
  end

  def database_config(uri, database)
    {
      "adapter" => "postgresql", "host" => uri.host || "127.0.0.1", "port" => uri.port || 5432,
      "username" => URI.decode_www_form_component(uri.user.to_s),
      "password" => URI.decode_www_form_component(uri.password.to_s), "database" => database, "pool" => 5
    }
  end

  def admin_connection(uri, config)
    PG.connect(host: config.fetch("host"), port: config.fetch("port"),
               user: config.fetch("username"), password: config.fetch("password"),
               dbname: uri.path.delete_prefix("/").empty? ? "postgres" : uri.path.delete_prefix("/"))
  end

  def available_ports
    # Holding both sockets while reserving prevents selecting the same port.
    sockets = 2.times.map { TCPServer.new("127.0.0.1", 0) }
    sockets.map { |socket| socket.addr[1] }
  ensure
    sockets&.each(&:close)
  end

  def exercise_partitions(config, connection)
    http_port, proxy_port = available_ports

    Dir.mktmpdir("rewindly-split-acceptance") do |directory|
      [%w[0 0], %w[0 1], %w[1 0]].each do |preload, seed|
        events_path = File.join(directory, "events-#{preload}-#{seed}.jsonl")
        run_partition_suite(config, http_port, proxy_port, events_path, preload: preload, seed: seed)
        assert_partition_isolation(events_path, proxy_port)
        assert_equal 0, connection.exec("SELECT COUNT(*) FROM partition_events").getvalue(0, 0).to_i
      end
    end
  end

  def suite_environment(config, http_port, proxy_port)
    {
      "REWINDLY_SPLIT_DATABASE_CONFIG" => JSON.generate(config),
      "REWINDLY_SPLIT_HTTP_ADDR" => "127.0.0.1:#{http_port}",
      "REWINDLY_SPLIT_PROXY_PORT" => proxy_port.to_s,
      "REWINDLYD_PATH" => ENV.fetch("REWINDLYD_PATH"),
      "MT_NO_PLUGINS" => "1"
    }
  end

  def run_partition_suite(config, http_port, proxy_port, events_path, preload:, seed:)
    env = suite_environment(config, http_port, proxy_port).merge(
      "REWINDLY_SPLIT_PRELOAD" => preload, "REWINDLY_SPLIT_SEED" => seed, "REWINDLY_SPLIT_EVENTS" => events_path
    )
    output, status = Open3.capture2e(env, RbConfig.ruby, "-Ilib", "exe/rewindly-test",
                                     RbConfig.ruby, "-Ilib", "test/fixtures/split_connection/suite.rb")
    assert status.success?, output
  end

  def assert_partition_isolation(events_path, proxy_port)
    events = File.readlines(events_path).map { |line| JSON.parse(line) }
    assert_equal(%w[direct direct proxy proxy], events.map { |event| event.fetch("mode") })
    direct, proxy = events.partition { |event| event.fetch("mode") == "direct" }
    refute_equal direct.first.fetch("pid"), proxy.first.fetch("pid")
    [direct, proxy].each do |partition|
      assert_equal 1, partition.map { |event| event.fetch("pool") }.uniq.size
      assert_equal 1, partition.map { |event| event.fetch("backend") }.uniq.size
    end
    assert(direct.all? { |event| event.fetch("session").nil? })
    assert(proxy.all? { |event| event.fetch("session") == proxy_port })
  end
end
