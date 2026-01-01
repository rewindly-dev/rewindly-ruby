# frozen_string_literal: true

require 'test_helper'

class SQLiteSessionTest < Minitest::Test
  def setup
    @events = []
    @session = Rewindly::Session.new(sqlite_config)
  end

  def test_file_connection_options_and_identifier
    assert_equal :sqlite, @session.db_type
    assert_equal 16_302, @session.session_id
    assert_nil Rewindly::DBType.default_port(:sqlite)
    assert_nil @session.config[:upstream]
    assert_equal({ adapter: 'sqlite3', database: File.expand_path('tmp/test database.sqlite3') },
                 @session.connection_options)
    assert_equal "sqlite3:#{File.expand_path('tmp/test%20database.sqlite3')}", @session.url
    assert_raises(Rewindly::SessionError) { @session.proxy_addr }
  end

  def test_create_sends_file_path_without_an_upstream
    @session.stub(:http_post, lambda { |_uri, body|
      assert_equal File.expand_path('tmp/test database.sqlite3'), body[:database]
      assert_nil body[:upstream]
      assert_equal 16_302, body[:port]
      response(Net::HTTPCreated, '201')
    }) { assert_same @session, @session.create }
  end

  def test_setup_and_end_close_connections_before_http_and_reconnect_after_success
    @session.stub(:http_post, lambda { |uri|
      @events << uri.path
      response(Net::HTTPOK, '200', '{"restore_tables":[],"restore_all_dependents":false}')
    }) do
      @session.setup_completed
      assert_equal({ restore_tables: [], restore_all_dependents: false }, @session.end_test)
    end
    assert_equal [:disconnect, '/sessions/16302/setup', :reconnect,
                  :disconnect, '/sessions/16302/test/end', :reconnect], @events
  end

  def test_restore_failure_keeps_connections_closed_and_allows_retry
    @session.stub(:http_post, response(Net::HTTPConflict, '409', '{"error":"busy"}')) do
      assert_raises(Rewindly::SessionError) { @session.end_test }
    end
    assert_equal [:disconnect], @events
    @session.stub(:http_post, response(Net::HTTPOK, '200', '{}')) { @session.end_test }
    assert_equal %i[disconnect disconnect reconnect], @events
  end

  def test_setup_failure_does_not_reconnect
    @session.stub(:http_post, response(Net::HTTPConflict, '409', '{"error":"already setup"}')) do
      assert_raises(Rewindly::SessionError) { @session.setup_completed }
    end
    assert_equal [:disconnect], @events
  end

  def test_disconnect_failure_prevents_restore
    @session.config[:disconnect] = -> { raise 'cannot quiesce' }
    @session.stub(:http_post, ->(*) { flunk 'must not restore while application is active' }) do
      assert_raises(RuntimeError) { @session.end_test }
    end
    assert_empty @events
  end

  def test_close_disconnects_without_reopening_database
    @session.stub(:http_delete, lambda { |_uri|
      @events << :delete
      response(Net::HTTPNoContent, '204')
    }) { @session.close }
    assert_equal %i[disconnect delete], @events
  end

  def test_rejects_memory_uri_and_invalid_path_values
    ['', ':memory:', 'file:/tmp/db.sqlite3', 123].each do |database|
      assert_raises(ArgumentError) { Rewindly::Session.new(sqlite_config.merge(database: database)) }
    end
  end

  def test_requires_connection_lifecycle_hooks
    %i[disconnect reconnect].each do |hook|
      assert_raises(ArgumentError) { Rewindly::Session.new(sqlite_config.merge(hook => nil)) }
      assert_raises(ArgumentError) { Rewindly::Session.new(sqlite_config.merge(hook => true)) }
    end
  end

  def test_rejects_options_that_cannot_apply_to_whole_database_restoration
    { upstream: 'localhost', user: 'root', password: '', search_path: 'main',
      except_tables: { users: { cached: true } }, passthrough: true }.each do |key, value|
      assert_raises(ArgumentError) { Rewindly::Session.new(sqlite_config.merge(key => value)) }
    end
  end

  private

  def sqlite_config
    { db_type: :sqlite, database: 'tmp/test database.sqlite3', worker_id: 2,
      disconnect: -> { @events << :disconnect }, reconnect: -> { @events << :reconnect } }
  end

  def response(type, code, body = '')
    result = type.new('1.1', code, type.name)
    result.instance_variable_set(:@body, body)
    result.instance_variable_set(:@read, true)
    result
  end
end
