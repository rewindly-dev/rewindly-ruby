# frozen_string_literal: true

require "test_helper"
require "active_record/fixtures"
require "tmpdir"
require "minitest/mock"
require "support/ci_acceptance"

# Exercises only the responsibility owned by the Rails data adapter: capturing
# Active Record values and restoring mutable baseline rows. Core tracking and
# cleanup have separate database integration tests.
class PostgreSQLFixtureRestoreAcceptanceTest < Minitest::Test
  TABLES = %w[rewindly_acceptance_accounts rewindly_acceptance_profiles].freeze

  def setup
    skip "set REWINDLY_RAILS_ACCEPTANCE_POSTGRES=1 to run" unless acceptance_enabled?

    @previous_configuration = current_configuration
    ActiveRecord::Base.establish_connection(database_url)
    @connection = ActiveRecord::Base.connection
    @schema = "rewindly_rails_acceptance_#{Process.pid}"
    @previous_search_path = @connection.schema_search_path
    create_schema
    configure_lifecycle
    @baseline = snapshot
  end

  def teardown
    return unless defined?(@connection) && @connection

    Rewindly::Rails::FixtureLifecycle.reset!
    @connection.schema_search_path = @previous_search_path
    @connection.execute("DROP SCHEMA IF EXISTS #{@connection.quote_table_name(@schema)} CASCADE")
    ActiveRecord::Base.connection_pool.disconnect!
    ActiveRecord::Base.establish_connection(@previous_configuration) if @previous_configuration
  end

  def test_discovers_inserted_tables_without_repeating_erb
    lifecycle = Rewindly::Rails::FixtureLifecycle
    lifecycle.reset!
    lifecycle.defer_table_discovery!
    @connection.execute("CREATE TABLE discovery_items (id integer PRIMARY KEY)")
    ActiveRecord::FixtureSet.reset_cache
    Dir.mktmpdir do |dir|
      counter = write_discovery_fixture(dir)
      sent = load_discovery_fixture(lifecycle, dir)
      assert_equal({ "discovery_items" => { cached: true } }, sent[:except_tables])
      assert_equal "x", File.read(counter)
    end
  ensure
    ActiveRecord::FixtureSet.reset_cache
  end

  def test_restores_updated_typed_baseline_values
    @connection.execute(<<~SQL)
      UPDATE rewindly_acceptance_accounts
      SET name = 'changed',
          preferences = '{"locale":"ja"}'::jsonb,
          raw_preferences = '{"changed":true}'::json,
          document = '<changed/>'::xml,
          location = point(3, 4),
          token = decode('abcd', 'hex')
      WHERE id = 1
    SQL

    Rewindly::Rails::FixtureLifecycle.restore!(["rewindly_acceptance_accounts"])

    assert_equal @baseline, snapshot
  end

  def test_large_single_table_restore_after_reconnect
    @connection.execute("UPDATE rewindly_acceptance_profiles SET bio = repeat('x', 5000)")
    configure_lifecycle
    original = snapshot
    2.times do |index|
      if index == 1
        @connection.reconnect!
        @connection.execute("SET search_path TO #{@connection.quote_table_name(@schema)}")
      end
      @connection.execute("DELETE FROM rewindly_acceptance_profiles")
      Rewindly::Rails::FixtureLifecycle.restore!(["rewindly_acceptance_profiles"])
      assert_equal original, snapshot
    end
  end

  def test_unchanged_comparable_row_is_not_updated
    row_version = @connection.select_value("SELECT xmin::text FROM rewindly_acceptance_profiles")

    Rewindly::Rails::FixtureLifecycle.restore!(["rewindly_acceptance_profiles"])

    assert_equal row_version, @connection.select_value("SELECT xmin::text FROM rewindly_acceptance_profiles")
  end

  def test_restores_deleted_parent_and_cascaded_child
    @connection.execute("DELETE FROM rewindly_acceptance_accounts WHERE id = 1")
    assert_equal 0, row_count("rewindly_acceptance_accounts")
    assert_equal 0, row_count("rewindly_acceptance_profiles")

    Rewindly::Rails::FixtureLifecycle.restore!(["rewindly_acceptance_accounts"])

    assert_equal @baseline, snapshot
  end

  private

  def load_discovery_fixture(lifecycle, dir)
    sets = ActiveRecord::FixtureSet.create_fixtures(dir, ["discovery_items"]).index_by(&:name)
    sent = nil
    Rewindly::Rails.stub(:setup_completed, ->(**options) { sent = options }) do
      lifecycle.fixture_loaded!(sets)
    end
    sent
  end

  def write_discovery_fixture(dir)
    counter = File.join(dir, "calls")
    File.write(File.join(dir, "discovery_items.yml"), <<~YAML)
      <% File.open(#{counter.inspect}, "a") { |file| file.write("x") } %>
      item:
        id: 1
    YAML
    counter
  end

  def acceptance_enabled?
    ENV["REWINDLY_RAILS_ACCEPTANCE_POSTGRES"] == "1"
  end

  def database_url
    ENV.fetch(
      "REWINDLY_RAILS_ACCEPTANCE_DATABASE_URL",
      "postgresql://rewindly:rewindly@127.0.0.1:5432/rewindly_test"
    )
  end

  def current_configuration
    return unless ActiveRecord::Base.connected?

    ActiveRecord::Base.connection_pool.db_config.configuration_hash
  end

  def create_schema
    quoted_schema = @connection.quote_table_name(@schema)
    @connection.execute("DROP SCHEMA IF EXISTS #{quoted_schema} CASCADE")
    @connection.execute("CREATE SCHEMA #{quoted_schema}")
    @connection.schema_search_path = @schema
    @connection.execute(<<~SQL)
      CREATE TABLE rewindly_acceptance_accounts (
        id BIGINT PRIMARY KEY,
        name TEXT NOT NULL,
        name_length INTEGER GENERATED ALWAYS AS (length(name)) STORED,
        preferences JSONB NOT NULL,
        raw_preferences JSON NOT NULL,
        document XML NOT NULL,
        location POINT NOT NULL,
        token BYTEA NOT NULL,
        created_at TIMESTAMPTZ NOT NULL
      )
    SQL
    @connection.execute(<<~SQL)
      CREATE TABLE rewindly_acceptance_profiles (
        id BIGINT PRIMARY KEY,
        account_id BIGINT NOT NULL
          REFERENCES rewindly_acceptance_accounts(id) ON DELETE CASCADE,
        bio TEXT NOT NULL
      )
    SQL
    @connection.execute(<<~SQL)
      INSERT INTO rewindly_acceptance_accounts
        (id, name, preferences, raw_preferences, document, location, token, created_at)
      VALUES
        (1, 'baseline', '{"locale":"en","enabled":true}'::jsonb,
         '{"repeat":1, "repeat":2}'::json, '<baseline/>'::xml, point(1, 2),
         decode('00ff', 'hex'), '2026-01-02 03:04:05+00')
    SQL
    @connection.execute(<<~SQL)
      INSERT INTO rewindly_acceptance_profiles (id, account_id, bio)
      VALUES (10, 1, 'baseline profile')
    SQL
  end

  def configure_lifecycle
    lifecycle = Rewindly::Rails::FixtureLifecycle
    lifecycle.reset!
    lifecycle.instance_variable_set(:@fixture_tables, TABLES)
    lifecycle.instance_variable_set(:@baseline_tables, TABLES)
    lifecycle.send(:capture_baseline!)
    lifecycle.instance_variable_set(:@restore_all_dependents, false)
  end

  def snapshot
    TABLES.to_h do |table|
      quoted = @connection.quote_table_name(table)
      [table, @connection.select_all("SELECT * FROM #{quoted} ORDER BY id").to_a]
    end
  end

  def row_count(table)
    @connection.select_value("SELECT COUNT(*) FROM #{@connection.quote_table_name(table)}").to_i
  end
end
