# frozen_string_literal: true

require_relative "test_helper"
require "minitest/mock"

class FixtureLifecycleTest < Minitest::Test
  FixtureSet = Struct.new(:table_rows)
  RecordingConnection = Struct.new(:adapter_name, :executions) do
    def disable_referential_integrity
      yield
    end

    def columns(_table) = []

    def quote_table_name(name)
      %Q{"#{name}"}
    end

    def quote_column_name(name)
      %Q{"#{name}"}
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
      %Q{"#{name}"}
    end

    def quote_column_name(name)
      %Q{"#{name}"}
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

    tables = lifecycle.send(:restoration_tables, ["public.accounts"])

    assert_equal ["accounts"], tables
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

  def test_mysql_restore_orders_parents_first_and_retries_only_the_fk_failure
    lifecycle = Rewindly::Rails::FixtureLifecycle
    lifecycle.instance_variable_set(:@fixture_tables, %w[profiles accounts])
    lifecycle.instance_variable_set(:@dependent_tables, { "accounts" => ["profiles"] })
    lifecycle.instance_variable_set(:@mutating_dependent_tables, {})
    lifecycle.instance_variable_set(:@primary_keys, { "accounts" => ["id"], "profiles" => ["id"] })
    lifecycle.instance_variable_set(:@baseline_rows, {
      "accounts" => fixture_result([{ "id" => 1, "name" => "Account" }]),
      "profiles" => fixture_result([{ "id" => 2, "account_id" => 1 }])
    })
    connection = RecordingConnection.new("Mysql2", [])
    events = []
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
    ActiveRecord::Base.stub(:connection, connection) do
      connection.stub(:execute, execute) do
        connection.stub(:disable_referential_integrity, without_checks) do
          lifecycle.restore!(%w[profiles accounts])
        end
      end
    end

    assert_equal ["accounts", "profiles", :disable_checks, "profiles"], events
  end

  def test_captures_each_fk_catalog_once_and_retains_both_graphs
    lifecycle = Rewindly::Rails::FixtureLifecycle
    lifecycle.instance_variable_set(:@fixture_tables, %w[accounts profiles])
    foreign_key = Struct.new(:to_table, :options)
    calls = []
    connection = Object.new
    connection.define_singleton_method(:foreign_keys) do |table|
      calls << table
      table == "profiles" ? [foreign_key.new("accounts", {}),
        foreign_key.new("groups", { on_delete: :cascade })] : []
    end

    all, mutating = lifecycle.send(:build_dependency_graphs, connection)

    assert_equal %w[accounts profiles], calls
    assert_equal({ "accounts" => ["profiles"], "groups" => ["profiles"] }, all)
    assert_equal({ "groups" => ["profiles"] }, mutating)
  end

  def test_postgres_restore_batches_upserts_in_referential_order_without_disabling_triggers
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
    lifecycle.instance_variable_set(
      :@primary_keys,
      { "accounts" => ["id"], "profiles" => ["id"] }
    )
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
    lifecycle.instance_variable_set(
      :@primary_keys,
      { "accounts" => ["id"], "profiles" => ["id"] }
    )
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

    assert_operator sql.index('DISABLE TRIGGER ALL'), :<, sql.index('INSERT INTO')
    assert_operator sql.rindex('INSERT INTO'), :<, sql.index('ENABLE TRIGGER ALL')
  end

  def test_restore_preserves_whitespace_in_baseline_values
    lifecycle = Rewindly::Rails::FixtureLifecycle
    lifecycle.instance_variable_set(:@fixture_tables, ["accounts"])
    lifecycle.instance_variable_set(:@mutating_dependent_tables, {})
    lifecycle.instance_variable_set(:@primary_keys, { "accounts" => ["id"] })
    name = "  First  line\n    Second line  "
    lifecycle.instance_variable_set(:@baseline_rows, { "accounts" => fixture_result([{ "id" => 1, "name" => name }]) })

    ["PostgreSQL", "Mysql2"].each do |adapter|
      connection = RecordingConnection.new(adapter, [])
      ActiveRecord::Base.stub(:connection, connection) do
        lifecycle.restore!(["accounts"])
      end

      sql, = connection.executions.fetch(0)
      assert_includes sql, "VALUES (1, '#{name}')"
    end
  end

  def test_restore_reuses_generated_baseline_upsert_sql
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
    connection = CountingQuoteConnection.new("PostgreSQL", [], 0)

    ActiveRecord::Base.stub(:connection, connection) do
      lifecycle.restore!(["accounts"])
      lifecycle.restore!(["accounts"])
    end

    assert_equal 2, connection.executions.size
    assert_equal 2, connection.quote_calls
    assert_equal connection.executions[0][0], connection.executions[1][0]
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

    assert_equal %i[fixtures baseline start_test], events
  end

  private

  def fixture_test_class(events)
    base = Class.new do
      define_method(:initialize) { @events = events }
      define_method(:name) { "example" }

      private

      def setup_fixtures(_config = ActiveRecord::Base)
        @events << :fixtures
        @loaded_fixtures = { "accounts" => FixtureSet.new({ "accounts" => [] }) }
      end
    end

    Class.new(base) do
      prepend Rewindly::Rails::FixtureLifecycle::TestFixtures
    end
  end
end
