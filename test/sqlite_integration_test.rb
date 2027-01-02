# frozen_string_literal: true

require 'test_helper'
require 'sqlite3'
require 'tmpdir'
require 'socket'

# Opt in with REWINDLY_TEST_SQLITE=1 and REWINDLYD_PATH pointing at a core build
# that supports SQLite. No external database service is required.
class SQLiteIntegrationTest < Minitest::Test
  def setup
    skip 'Set REWINDLY_TEST_SQLITE=1 to run against a SQLite-capable daemon' unless ENV['REWINDLY_TEST_SQLITE'] == '1'

    @directory = Dir.mktmpdir('rewindly-ruby-sqlite')
    @database = File.join(@directory, 'test.sqlite3')
    connect
    @db.execute_batch(<<~SQL)
      PRAGMA journal_mode=WAL;
      CREATE TABLE users (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT);
      INSERT INTO users(name) VALUES ('baseline');
    SQL
    @daemon = Rewindly::Daemon.new(db_type: :sqlite, http_addr: "127.0.0.1:#{available_port}").start
    @session = Rewindly::Session.new(
      db_type: :sqlite, database: @database, control_plane: @daemon.control_plane_url,
      disconnect: method(:disconnect), reconnect: method(:connect)
    ).create
    @session.setup_completed
  end

  def teardown
    return unless @directory

    @session&.close
  ensure
    disconnect if @db
    @daemon&.stop
    FileUtils.remove_entry(@directory) if @directory
  end

  def test_commits_and_separate_connections_are_restored_after_a_raised_test
    error = assert_raises(RuntimeError) do
      @session.with_test('real commit and error') do
        @db.execute_batch("BEGIN; UPDATE users SET name='changed'; COMMIT;")
        SQLite3::Database.new(@database) do |other|
          assert_equal 'changed', other.get_first_value('SELECT name FROM users')
          other.execute("INSERT INTO users(name) VALUES ('other connection')")
        end
        raise 'test failed'
      end
    end
    assert_equal 'test failed', error.message
    assert_equal [[1, 'baseline']], @db.execute('SELECT * FROM users')
    assert_equal 'connected', @session.status[:state]
  end

  def test_restoring_one_worker_preserves_the_other_file
    path = File.join(@directory, 'worker.sqlite3')
    worker = create_worker(path)
    worker.start_test('second worker')
    SQLite3::Database.new(path) { |db| db.execute('INSERT INTO events VALUES (2)') }
    @session.with_test('first worker') do
      @db.execute('DELETE FROM users')
      assert_empty @db.execute('SELECT * FROM users')
    end
    assert_equal [[1, 'baseline']], @db.execute('SELECT * FROM users')
    SQLite3::Database.new(path) { |db| assert_equal [[2]], db.execute('SELECT * FROM events') }
    worker.end_test
    SQLite3::Database.new(path) { |db| assert_empty db.execute('SELECT * FROM events') }
  ensure
    worker&.close
  end

  def test_rollback_and_repeated_tests_preserve_baseline
    @session.with_test('next test') do
      @db.execute_batch("BEGIN; INSERT INTO users(name) VALUES ('rollback');")
      assert_equal 2, @db.get_first_value('SELECT COUNT(*) FROM users')
      @db.execute('ROLLBACK')
      assert_equal [[1, 'baseline']], @db.execute('SELECT * FROM users')
    end
    assert_equal [[1, 'baseline']], @db.execute('SELECT * FROM users')
    @session.with_test('delete') do
      @db.execute('DELETE FROM users')
    end
    assert_equal [[1, 'baseline']], @db.execute('SELECT * FROM users')
  end

  def test_close_during_a_test_restores_baseline_and_leaves_connections_closed
    @session.start_test('close while active')
    @db.execute('DELETE FROM users')
    @session.close
    @session = nil
    assert_nil @db
    SQLite3::Database.new(@database) do |database|
      assert_equal [[1, 'baseline']], database.execute('SELECT * FROM users')
    end
  end

  private

  def connect
    @db = SQLite3::Database.new(@database)
  end

  def create_worker(path)
    # Each block closes the second file before setup or restoration.
    SQLite3::Database.new(path) { |db| db.execute('CREATE TABLE events (id INTEGER PRIMARY KEY)') }
    Rewindly::Session.new(
      db_type: :sqlite, database: path, control_plane: @daemon.control_plane_url,
      worker_id: 1, disconnect: -> {}, reconnect: -> {}
    ).create.tap(&:setup_completed)
  end

  def disconnect
    @db&.close
    @db = nil
  end

  def available_port
    TCPServer.open('127.0.0.1', 0) { |server| server.addr[1] }
  end
end
