# frozen_string_literal: true

require "json"
require "pg"
require "active_record"
require "active_record/fixtures"
require "active_support/test_case"
require "minitest/autorun"

database_config = JSON.parse(ENV.fetch("REWINDLY_SPLIT_DATABASE_CONFIG"))
ActiveRecord::Base.establish_connection(database_config)
ActiveSupport::TestCase.include(ActiveRecord::TestFixtures)

# Exercise the real framework adapter and DB driver without an application.
module Rails
  class << self
    attr_accessor :configuration
  end
end
Rails.configuration = Struct.new(:database_configuration).new({ "test" => database_config })

require "rewindly/rails"
Rewindly::Rails.configure do |config|
  config.enabled = true
  config.db_type = :postgres
  config.http_addr = ENV.fetch("REWINDLY_SPLIT_HTTP_ADDR")
  config.base_port = ENV.fetch("REWINDLY_SPLIT_PROXY_PORT").to_i
  config.preload_fixtures = ENV["REWINDLY_SPLIT_PRELOAD"] == "1"
end
require "rewindly/rails/minitest"

class SplitConnectionTest < ActiveSupport::TestCase
  self.use_transactional_tests = Rewindly::Rails.transactional_tests?
  self.test_order = :alpha

  setup do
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
    expected_port = proxy ? ENV.fetch("REWINDLY_SPLIT_PROXY_PORT").to_i :
      JSON.parse(ENV.fetch("REWINDLY_SPLIT_DATABASE_CONFIG")).fetch("port")
    assert_equal expected_port, pool.db_config.configuration_hash.fetch(:port)
    assert_equal !proxy, Rewindly::Rails.session.nil?
    assert_equal proxy ? 0 : 1, connection.open_transactions

    ActiveRecord::Base.transaction do
      connection.execute("INSERT INTO partition_events (payload) VALUES ('body')")
    end
    assert_equal 2, row_count

    # An independent upstream client sees committed proxy writes, while the
    # direct partition keeps its setup/body writes inside Rails' transaction.
    config = JSON.parse(ENV.fetch("REWINDLY_SPLIT_DATABASE_CONFIG"))
    observer = PG.connect(host: config.fetch("host"), port: config.fetch("port"),
      dbname: config.fetch("database"), user: config.fetch("username"), password: config.fetch("password"))
    assert_equal proxy ? 2 : 0, observer.exec("SELECT COUNT(*) FROM partition_events").getvalue(0, 0).to_i

    File.open(ENV.fetch("REWINDLY_SPLIT_EVENTS"), "a") do |file|
      file.puts JSON.generate(mode: ENV.fetch("REWINDLY_TEST_MODE"), name: name,
        pid: Process.pid, pool: pool.object_id, backend: connection.select_value("SELECT pg_backend_pid()"),
        port: expected_port, session: Rewindly::Rails.session&.proxy_port)
    end
  ensure
    observer&.close
  end
end
