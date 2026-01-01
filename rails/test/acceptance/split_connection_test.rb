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
    skip "set REWINDLY_RAILS_ACCEPTANCE_SPLIT=1 to run" unless ENV["REWINDLY_RAILS_ACCEPTANCE_SPLIT"] == "1"

    uri = URI(ENV.fetch("REWINDLY_RAILS_ACCEPTANCE_DATABASE_URL",
      "postgresql://postgres:postgres@127.0.0.1:5432/postgres"))
    database = "rewindly_split_#{Process.pid}_#{rand(1_000_000)}"
    config = {
      "adapter" => "postgresql", "host" => uri.host || "127.0.0.1", "port" => uri.port || 5432,
      "username" => URI.decode_www_form_component(uri.user.to_s),
      "password" => URI.decode_www_form_component(uri.password.to_s), "database" => database, "pool" => 5
    }
    admin = PG.connect(host: config.fetch("host"), port: config.fetch("port"),
      user: config.fetch("username"), password: config.fetch("password"),
      dbname: uri.path.delete_prefix("/").empty? ? "postgres" : uri.path.delete_prefix("/"))
    admin.exec("CREATE DATABASE #{PG::Connection.quote_ident(database)}")
    created = true
    connection = PG.connect(host: config.fetch("host"), port: config.fetch("port"),
      user: config.fetch("username"), password: config.fetch("password"), dbname: database)
    connection.exec("CREATE TABLE partition_events (id BIGSERIAL PRIMARY KEY, payload TEXT NOT NULL)")

    # Holding both sockets while reserving prevents selecting the same port.
    sockets = 2.times.map { TCPServer.new("127.0.0.1", 0) }
    http_port, proxy_port = sockets.map { |socket| socket.addr[1] }
    sockets.each(&:close)

    Dir.mktmpdir("rewindly-split-acceptance") do |directory|
      %w[0 1].each do |preload|
        events_path = File.join(directory, "events-#{preload}.jsonl")
        env = {
          "REWINDLY_SPLIT_DATABASE_CONFIG" => JSON.generate(config),
          "REWINDLY_SPLIT_HTTP_ADDR" => "127.0.0.1:#{http_port}",
          "REWINDLY_SPLIT_PROXY_PORT" => proxy_port.to_s,
          "REWINDLY_SPLIT_PRELOAD" => preload,
          "REWINDLY_SPLIT_EVENTS" => events_path,
          "REWINDLYD_PATH" => ENV.fetch("REWINDLYD_PATH"),
          "MT_NO_PLUGINS" => "1"
        }
        output, status = Open3.capture2e(env, RbConfig.ruby, "-Ilib", "exe/rewindly-test",
          RbConfig.ruby, "-Ilib", "test/fixtures/split_connection/suite.rb")
        assert status.success?, output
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
        assert_equal 0, connection.exec("SELECT COUNT(*) FROM partition_events").getvalue(0, 0).to_i
      end
    end
  ensure
    sockets&.each { |socket| socket.close unless socket.closed? }
    connection&.close
    admin.exec("DROP DATABASE #{PG::Connection.quote_ident(database)} WITH (FORCE)") if created
    admin&.close
  end
end
