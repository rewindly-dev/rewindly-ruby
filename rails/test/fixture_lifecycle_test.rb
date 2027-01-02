# frozen_string_literal: true

require_relative "test_helper"
require "minitest/mock"
require "active_record/fixtures"

module FixtureTestSupport
  FixtureSet = Struct.new(:table_rows)
  RecordingConnection = Struct.new(:adapter_name, :executions) do
    def disable_referential_integrity
      yield
    end

    def columns(_table) = []

    def quote_table_name(name)
      %("#{name}")
    end

    def quote_column_name(name)
      %("#{name}")
    end

    def quote(value)
      value.is_a?(String) ? "'#{value}'" : value.to_s
    end

    def execute(sql, name)
      executions << [sql, name]
    end
  end

  CountingQuoteConnection = Struct.new(:adapter_name, :executions, :quote_calls) do
    def disable_referential_integrity
      yield
    end

    def columns(_table) = []

    def quote_table_name(name)
      %("#{name}")
    end

    def quote_column_name(name)
      %("#{name}")
    end

    def quote(value)
      self.quote_calls += 1
      value.is_a?(String) ? "'#{value}'" : value.to_s
    end

    def execute(sql, name)
      executions << [sql, name]
    end
  end

  def fixture_result(rows)
    columns = rows.first.keys
    ActiveRecord::Result.new(columns, rows.map { |row| row.values_at(*columns) })
  end

  def setup
    @configuration = Rewindly::Rails::Configuration.new
    @configuration.preload_fixtures = true
    Rewindly::Rails.instance_variable_set(:@configuration, @configuration)
    Rewindly::Rails::FixtureLifecycle.reset!
  end

  def teardown
    Rewindly::Rails::FixtureLifecycle.reset!
    Rewindly::Rails.instance_variable_set(:@configuration, nil)
    Rewindly::Rails.instance_variable_set(:@session, nil)
  end
end

class FixtureLifecycleTest < Minitest::Test
  include FixtureTestSupport

  def test_discovery_keeps_join_tables_and_configured_baselines
    @configuration.except_tables = { "seeds" => { cached: true }, "audit" => { cached: false } }
    lifecycle = Rewindly::Rails::FixtureLifecycle
    set = loaded_join_tables(lifecycle)
    lifecycle.stub(:capture_baseline!, nil) do
      lifecycle.defer_table_discovery!
      Rewindly::Rails.stub(:setup_completed, lambda { |except_tables:|
        assert_equal %w[accounts_profiles profiles], except_tables.keys
        raise Rewindly::SessionError, "setup failed"
      }) do
        assert_raises(Rewindly::SessionError) { lifecycle.fixture_loaded!("profiles" => set) }
      end
    end
    refute lifecycle.loaded?
    assert_equal %w[accounts_profiles profiles seeds], lifecycle.baseline_tables
    refute @configuration.except_tables.key?("profiles")
  end

  def test_fixture_tables_are_added_to_pk_cached_exceptions
    @configuration.except_tables = { "seeds" => { cached: false } }
    lifecycle = Rewindly::Rails::FixtureLifecycle
    lifecycle.instance_variable_set(:@fixture_tables, %w[accounts profiles])

    lifecycle.send(:add_fixture_tables_to_exceptions!)

    assert_equal({ cached: false }, @configuration.except_tables.fetch("seeds"))
    assert_equal({ cached: true }, @configuration.except_tables.fetch("accounts"))
    assert_equal({ cached: true }, @configuration.except_tables.fetch("profiles"))
  end

  def test_cached_master_tables_are_included_in_the_row_baseline
    @configuration.except_tables = {
      "schema_migrations" => { cached: false },
      "locales" => { cached: true },
      "product_field_definitions" => { "cached" => true }
    }
    lifecycle = Rewindly::Rails::FixtureLifecycle
    lifecycle.instance_variable_set(:@fixture_tables, %w[accounts profiles])

    lifecycle.send(:add_fixture_tables_to_exceptions!)

    assert_equal(
      %w[accounts locales product_field_definitions profiles],
      lifecycle.send(:cached_exception_tables)
    )
  end

  def test_restoration_tables_include_cached_master_tables
    lifecycle = Rewindly::Rails::FixtureLifecycle
    lifecycle.instance_variable_set(:@fixture_tables, ["accounts"])
    lifecycle.instance_variable_set(:@baseline_tables, %w[accounts locales])
    lifecycle.instance_variable_set(:@dependent_tables, {})
    lifecycle.instance_variable_set(:@mutating_dependent_tables, {})
    lifecycle.instance_variable_set(:@restore_all_dependents, false)

    assert_equal ["locales"], lifecycle.send(:restoration_tables, ["locales"])
  end

  def test_restoration_tables_include_fixture_dependents
    lifecycle = Rewindly::Rails::FixtureLifecycle
    lifecycle.instance_variable_set(:@fixture_tables, %w[accounts profiles settings])
    lifecycle.instance_variable_set(
      :@dependent_tables,
      { "accounts" => ["profiles"], "profiles" => ["settings"] }
    )
    lifecycle.instance_variable_set(:@restore_all_dependents, true)

    lifecycle.instance_variable_set(:@table_aliases, { "public.accounts" => "accounts" })
    tables = lifecycle.send(:restoration_tables, ["public.accounts"])

    assert_equal %w[accounts profiles settings], tables
  end

  def test_restoration_tables_only_include_mutating_fk_dependents_by_default
    lifecycle = Rewindly::Rails::FixtureLifecycle
    lifecycle.instance_variable_set(:@fixture_tables, %w[accounts profiles settings])
    lifecycle.instance_variable_set(
      :@dependent_tables,
      { "accounts" => ["profiles"], "profiles" => ["settings"] }
    )
    lifecycle.instance_variable_set(
      :@mutating_dependent_tables,
      { "accounts" => [], "profiles" => ["settings"] }
    )
    lifecycle.instance_variable_set(:@restore_all_dependents, false)

    lifecycle.instance_variable_set(:@table_aliases, { "public.accounts" => "accounts" })
    tables = lifecycle.send(:restoration_tables, ["public.accounts"])

    assert_equal ["accounts"], tables
  end

  def test_captures_each_fk_catalog_once_and_retains_both_graphs
    lifecycle = Rewindly::Rails::FixtureLifecycle
    lifecycle.instance_variable_set(:@fixture_tables, %w[accounts profiles])
    calls = []
    connection = catalog_connection(calls)
    all, mutating = lifecycle.send(:build_dependency_graphs, connection)

    assert_equal %w[accounts profiles], calls
    assert_equal({ "accounts" => ["profiles"], "groups" => ["profiles"] }, all)
    assert_equal({ "groups" => ["profiles"] }, mutating)
  end

  def test_restore_tables_uses_end_test_response
    result = {
      restore_tables: ["profiles"],
      restore_all_dependents: false
    }

    assert_equal ["profiles"], Rewindly::Rails::FixtureLifecycle.restore_tables(result)
    refute Rewindly::Rails::FixtureLifecycle.instance_variable_get(:@restore_all_dependents)
  end

  def test_restore_tables_uses_daemon_dependency_scope
    result = {
      restore_tables: ["accounts"],
      restore_all_dependents: false
    }

    assert_equal ["accounts"], Rewindly::Rails::FixtureLifecycle.restore_tables(result)
    refute Rewindly::Rails::FixtureLifecycle.instance_variable_get(:@restore_all_dependents)
  end

  private

  def loaded_join_tables(lifecycle)
    set = FixtureSet.new({ "profiles" => [], "accounts_profiles" => [] })
    set.extend(lifecycle::LoadedTableNames)
    set.table_rows
    set.table_rows = {}
    set
  end

  def catalog_connection(calls)
    foreign_key = Struct.new(:to_table, :options)
    connection = Object.new
    connection.define_singleton_method(:foreign_keys) do |table|
      calls << table
      if table == "profiles"
        [foreign_key.new("accounts", {}),
         foreign_key.new("groups", { on_delete: :cascade })]
      else
        []
      end
    end

    connection
  end
end

class MinitestFixtureHookTest < Minitest::Test
  include FixtureTestSupport

  def test_fixture_hook_reuses_rows_but_runs_rails_setup_for_each_test
    events = []
    test_class = fixture_test_class(events)
    lifecycle = Rewindly::Rails::FixtureLifecycle
    fixtures = { "accounts" => FixtureSet.new({ "accounts" => [] }) }

    lifecycle.instance_variable_set(:@loaded_fixtures, fixtures)
    test_case = test_class.new
    lifecycle.stub(:enabled?, true) do
      test_case.stub(:rewindly_start_tracking, nil) { test_case.send(:setup_fixtures) }
    end

    assert_same fixtures, test_case.instance_variable_get(:@loaded_fixtures)

    assert_equal [:setup], events
  end

  def test_fixture_hook_starts_tracking_after_initial_fixture_baseline
    events = []
    test_class = fixture_test_class(events)
    lifecycle = Rewindly::Rails::FixtureLifecycle

    lifecycle.stub(:enabled?, true) do
      lifecycle.stub(:loaded?, false) do
        lifecycle.stub(:fixture_loaded!, ->(_fixtures) { events << :baseline }) do
          Rewindly::Rails.stub(:start_test, ->(_name) { events << :start_test }) do
            test_class.new.send(:setup_fixtures)
          end
        end
      end
    end

    assert_equal %i[setup fixtures baseline start_test], events
  end

  private

  def fixture_test_class(events)
    base = Class.new do
      define_method(:initialize) { @events = events }
      define_method(:name) { "example" }

      private

      def setup_fixtures(config = ActiveRecord::Base)
        @events << :setup
        @loaded_fixtures = load_fixtures(config)
      end

      def load_fixtures(_config)
        @events << :fixtures
        { "accounts" => FixtureSet.new({ "accounts" => [] }) }
      end
    end

    Class.new(base) { prepend Rewindly::Rails::FixtureLifecycle::TestFixtures }
  end
end

class FixtureRestoreTest < Minitest::Test
  include FixtureTestSupport

  def test_mysql_restore_orders_parents_first_and_retries_only_the_fk_failure
    lifecycle = mysql_baseline
    connection = RecordingConnection.new("Mysql2", [])
    events = []
    ActiveRecord::Base.stub(:connection, connection) do
      with_missing_parent(connection, events) { lifecycle.restore!(%w[profiles accounts]) }
    end

    assert_equal ["accounts", "profiles", :disable_checks, "profiles"], events
  end

  def test_postgres_restore_batches_upserts_in_referential_order_without_disabling_triggers
    lifecycle = postgres_baseline
    connection = RecordingConnection.new("PostgreSQL", [])

    ActiveRecord::Base.stub(:connection, connection) do
      lifecycle.restore!(%w[accounts profiles])
    end

    assert_equal 1, connection.executions.size
    sql, name = connection.executions.first
    assert_equal "Rewindly fixture restore", name
    assert_includes sql, 'INSERT INTO "accounts"'
    assert_includes sql, ";\nINSERT INTO \"profiles\""
    refute_includes sql, "TRIGGER ALL"
    assert_operator sql.index('INSERT INTO "accounts"'), :<, sql.index('INSERT INTO "profiles"')
  end

  def test_postgres_restore_uses_scoped_trigger_batch_for_cyclic_dependencies
    lifecycle = cyclic_baseline
    connection = RecordingConnection.new("PostgreSQL", [])

    ActiveRecord::Base.stub(:connection, connection) do
      lifecycle.restore!(["accounts"])
    end

    assert_equal 1, connection.executions.size
    sql, = connection.executions.first
    assert_includes sql, 'ALTER TABLE "accounts" DISABLE TRIGGER ALL'
    assert_includes sql, 'ALTER TABLE "profiles" DISABLE TRIGGER ALL'
    assert_includes sql, 'ALTER TABLE "accounts" ENABLE TRIGGER ALL'
    assert_includes sql, 'ALTER TABLE "profiles" ENABLE TRIGGER ALL'

    assert_operator sql.index("DISABLE TRIGGER ALL"), :<, sql.index("INSERT INTO")
    assert_operator sql.rindex("INSERT INTO"), :<, sql.index("ENABLE TRIGGER ALL")
  end

  def test_restore_preserves_whitespace_in_baseline_values
    lifecycle = Rewindly::Rails::FixtureLifecycle
    lifecycle.instance_variable_set(:@fixture_tables, ["accounts"])
    lifecycle.instance_variable_set(:@mutating_dependent_tables, {})
    lifecycle.instance_variable_set(:@primary_keys, { "accounts" => ["id"] })
    name = "  First  line\n    Second line  "
    lifecycle.instance_variable_set(:@baseline_rows, { "accounts" => fixture_result([{ "id" => 1, "name" => name }]) })

    %w[PostgreSQL Mysql2].each do |adapter|
      connection = RecordingConnection.new(adapter, [])
      ActiveRecord::Base.stub(:connection, connection) do
        lifecycle.restore!(["accounts"])
      end

      sql, = connection.executions.fetch(0)
      assert_includes sql, "VALUES (1, '#{name}')"
    end
  end

  def test_restore_reuses_generated_baseline_upsert_sql
    lifecycle = cached_baseline
    connection = CountingQuoteConnection.new("PostgreSQL", [], 0)

    ActiveRecord::Base.stub(:connection, connection) do
      lifecycle.restore!(["accounts"])
      lifecycle.restore!(["accounts"])
    end

    assert_equal 2, connection.executions.size
    assert_equal 2, connection.quote_calls
    assert_equal connection.executions[0][0], connection.executions[1][0]
  end

  private

  def with_missing_parent(connection, events, &block)
    disabled = false
    execute = lambda do |sql, _name|
      table = sql[/INSERT INTO "(\w+)"/, 1]
      events << table
      raise ActiveRecord::InvalidForeignKey, "missing parent" if table == "profiles" && !disabled
    end
    without_checks = lambda do |&block|
      events << :disable_checks
      disabled = true
      block.call
    end
    connection.stub(:execute, execute) do
      connection.stub(:disable_referential_integrity, without_checks, &block)
    end
  end

  def mysql_baseline
    lifecycle = Rewindly::Rails::FixtureLifecycle
    lifecycle.instance_variable_set(:@fixture_tables, %w[profiles accounts])
    lifecycle.instance_variable_set(:@dependent_tables, { "accounts" => ["profiles"] })
    lifecycle.instance_variable_set(:@mutating_dependent_tables, {})
    lifecycle.instance_variable_set(:@primary_keys, { "accounts" => ["id"], "profiles" => ["id"] })
    lifecycle.instance_variable_set(:@baseline_rows, {
                                      "accounts" => fixture_result([{ "id" => 1, "name" => "Account" }]),
                                      "profiles" => fixture_result([{ "id" => 2, "account_id" => 1 }])
                                    })
    lifecycle
  end

  def postgres_baseline
    lifecycle = Rewindly::Rails::FixtureLifecycle
    lifecycle.instance_variable_set(:@fixture_tables, %w[profiles accounts])
    lifecycle.instance_variable_set(:@dependent_tables, { "accounts" => ["profiles"] })
    lifecycle.instance_variable_set(:@mutating_dependent_tables, {})
    lifecycle.instance_variable_set(:@restore_all_dependents, false)
    lifecycle.instance_variable_set(
      :@baseline_rows,
      {
        "accounts" => fixture_result([{ "id" => 1, "name" => "Account" }]),
        "profiles" => fixture_result([{ "id" => 2, "name" => "Profile" }])
      }
    )
    lifecycle.instance_variable_set(:@primary_keys, { "accounts" => ["id"], "profiles" => ["id"] })
    lifecycle
  end

  def cyclic_baseline
    lifecycle = Rewindly::Rails::FixtureLifecycle
    lifecycle.instance_variable_set(:@fixture_tables, %w[accounts profiles])
    lifecycle.instance_variable_set(
      :@dependent_tables,
      { "accounts" => ["profiles"], "profiles" => ["accounts"] }
    )
    lifecycle.instance_variable_set(:@restore_all_dependents, true)
    lifecycle.instance_variable_set(
      :@baseline_rows,
      {
        "accounts" => fixture_result([{ "id" => 1, "profile_id" => 2 }]),
        "profiles" => fixture_result([{ "id" => 2, "account_id" => 1 }])
      }
    )
    lifecycle.instance_variable_set(:@primary_keys, { "accounts" => ["id"], "profiles" => ["id"] })
    lifecycle
  end

  def cached_baseline
    lifecycle = Rewindly::Rails::FixtureLifecycle
    lifecycle.instance_variable_set(:@fixture_tables, ["accounts"])
    lifecycle.instance_variable_set(:@mutating_dependent_tables, {})
    lifecycle.instance_variable_set(:@restore_all_dependents, false)
    lifecycle.instance_variable_set(
      :@baseline_rows,
      { "accounts" => fixture_result([{ "id" => 1, "name" => "Account" }]) }
    )
    lifecycle.instance_variable_set(:@baseline_upsert_sql, {})
    lifecycle.instance_variable_set(:@primary_keys, { "accounts" => ["id"] })
    lifecycle
  end
end
