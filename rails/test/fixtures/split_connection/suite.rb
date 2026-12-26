# frozen_string_literal: true

require "minitest/autorun"
require_relative "database"
require "rewindly/rails/minitest"

if ENV["REWINDLY_SPLIT_SEED"] == "1"
  Rewindly::Rails.configuration.except_tables = { "partition_seeds" => { cached: true } }
  Rewindly::Rails.setup do
    ActiveRecord::Base.connection.execute("INSERT INTO partition_seeds VALUES (1) ON CONFLICT DO NOTHING")
  end
end

class SplitConnectionTest < ActiveSupport::TestCase
  self.use_transactional_tests = Rewindly::Rails.transactional_tests?
  self.test_order = :alpha

  setup do
    if ENV["REWINDLY_SPLIT_SEED"] == "1"
      assert_equal [1], connection.select_values("SELECT id FROM partition_seeds")
      connection.execute("INSERT INTO partition_seeds VALUES (2)")
    end
    assert_equal 0, row_count, "previous test leaked rows"
    connection.execute("INSERT INTO partition_events (payload) VALUES ('setup')")
  end

  teardown do
    connection.execute("INSERT INTO partition_events (payload) VALUES ('teardown')")
  end

  test "direct a" do
    verify_connection(proxy: false)
  end

  test "direct b" do
    verify_connection(proxy: false)
  end

  rewindly_test "proxy a" do
    verify_connection(proxy: true)
    db = connection
    inner = Minitest::Test.new("test_nested")
    inner.define_singleton_method(:setup) do
      db.execute("INSERT INTO partition_events (payload) VALUES ('inner setup')")
    end
    inner.define_singleton_method(:test_nested) { raise "inner failure" }
    inner.define_singleton_method(:teardown) do
      db.execute("INSERT INTO partition_events (payload) VALUES ('inner teardown')")
    end

    result = inner.run
    assert_equal ["inner failure"], result.failures.map(&:error).map(&:message)
    assert_equal 4, row_count, "nested writes should remain visible until outer teardown"
  end

  rewindly_test "proxy b" do
    verify_connection(proxy: true)
  end

  private

  def connection
    ActiveRecord::Base.connection
  end

  def row_count
    connection.select_value("SELECT COUNT(*) FROM partition_events").to_i
  end

  def verify_connection(proxy:)
    pool = ActiveRecord::Base.connection_pool
    expected_port = partition_port(proxy)
    assert_equal expected_port, pool.db_config.configuration_hash.fetch(:port)
    assert_equal !proxy, Rewindly::Rails.session.nil?
    assert_equal proxy ? 0 : 1, connection.open_transactions

    ActiveRecord::Base.transaction do
      connection.execute("INSERT INTO partition_events (payload) VALUES ('body')")
    end
    assert_equal 2, row_count

    # An independent upstream client sees committed proxy writes, while the
    # direct partition keeps its setup/body writes inside Rails' transaction.
    observer = upstream_connection
    assert_equal proxy ? 2 : 0, observer.exec("SELECT COUNT(*) FROM partition_events").getvalue(0, 0).to_i

    record_connection(pool, expected_port)
  ensure
    observer&.close
  end

  def partition_port(proxy)
    if proxy
      ENV.fetch("REWINDLY_SPLIT_PROXY_PORT").to_i
    else
      JSON.parse(ENV.fetch("REWINDLY_SPLIT_DATABASE_CONFIG")).fetch("port")
    end
  end

  def upstream_connection
    config = JSON.parse(ENV.fetch("REWINDLY_SPLIT_DATABASE_CONFIG"))
    PG.connect(host: config.fetch("host"), port: config.fetch("port"),
               dbname: config.fetch("database"), user: config.fetch("username"), password: config.fetch("password"))
  end

  def record_connection(pool, expected_port)
    File.open(ENV.fetch("REWINDLY_SPLIT_EVENTS"), "a") do |file|
      file.puts JSON.generate(mode: ENV.fetch("REWINDLY_TEST_MODE"), name: name,
                              pid: Process.pid, pool: pool.object_id,
                              backend: connection.select_value("SELECT pg_backend_pid()"),
                              port: expected_port, session: Rewindly::Rails.session&.proxy_port)
    end
  end
end
