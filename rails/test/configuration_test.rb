# frozen_string_literal: true

require "test_helper"

class ConfigurationTest < Minitest::Test
  def setup
    @config = Rewindly::Rails::Configuration.new
  end

  def test_default_values
    assert_nil @config.binary # nil to allow REWINDLYD_PATH env fallback
    assert_nil @config.upstream
    assert_nil @config.db_type
    assert_equal "warn", @config.log_level
    assert_equal 5, @config.start_timeout
  end

  def test_binary_can_be_set
    @config.binary = "/custom/path/to/rewindlyd"
    assert_equal "/custom/path/to/rewindlyd", @config.binary
  end

  def test_enabled_default_without_rails
    refute @config.enabled?
  end

  def test_enabled_can_be_set
    @config.enabled = true
    assert @config.enabled?

    @config.enabled = false
    refute @config.enabled?
  end

  def test_effective_worker_id_from_env
    ENV["TEST_ENV_NUMBER"] = "3"
    assert_equal 3, @config.effective_worker_id
  ensure
    ENV.delete("TEST_ENV_NUMBER")
  end

  def test_effective_worker_id_default
    ENV.delete("TEST_ENV_NUMBER")
    assert_equal 0, @config.effective_worker_id
  end

  def test_effective_worker_id_can_be_set_manually
    @config.worker_id = 5
    assert_equal 5, @config.effective_worker_id
  end

  def test_manual_worker_id_overrides_env
    ENV["TEST_ENV_NUMBER"] = "3"
    @config.worker_id = 7
    assert_equal 7, @config.effective_worker_id
  ensure
    ENV.delete("TEST_ENV_NUMBER")
  end

  def test_effective_db_type_default_without_rails
    # Without Rails, effective_db_type returns nil (no adapter info available)
    assert_nil @config.effective_db_type
  end

  def test_trilogy_uses_the_mysql_proxy_by_default
    @config.instance_variable_set(:@test_configuration, { "adapter" => "trilogy" })

    assert_equal :mysql, @config.effective_db_type
    assert_equal "127.0.0.1:3306", @config.effective_upstream
    assert_equal 13_306, @config.effective_base_port
  end

  def test_effective_db_type_can_be_set
    @config.db_type = :postgres
    assert_equal :postgres, @config.effective_db_type
  end

  def test_to_proxy_config
    @config.db_type = :mysql
    @config.binary = "/path/to/rewindlyd"

    proxy_config = @config.to_proxy_config

    assert_equal :mysql, proxy_config[:db_type]
    assert_equal "/path/to/rewindlyd", proxy_config[:binary]
    assert_equal "warn", proxy_config[:log_level]
  end

  def test_effective_log_level_with_string
    @config.log_level = "info"
    assert_equal "info", @config.effective_log_level
  end

  def test_effective_log_level_with_symbol
    @config.log_level = :debug
    assert_equal "debug", @config.effective_log_level
  end

  def test_to_proxy_config_converts_symbol_log_level
    @config.db_type = :mysql
    @config.log_level = :info

    proxy_config = @config.to_proxy_config

    assert_equal "info", proxy_config[:log_level]
  end

  def test_database_uses_manual_setting_when_set
    @config.database = "custom_test_db"
    assert_equal "custom_test_db", @config.database
  end

  def test_database_uses_activerecord_connection_pool_db_config
    skip "ActiveRecord not available" unless defined?(ActiveRecord::Base)

    # Mock connection_pool.db_config to return a worker-specific database name
    mock_db_config = Struct.new(:database).new("myapp_test_5")
    mock_connection_pool = Struct.new(:db_config).new(mock_db_config)

    ActiveRecord::Base.stub(:connection_pool, mock_connection_pool) do
      assert_equal "myapp_test_5", @config.database
    end
  end

  def test_database_falls_back_when_connection_is_not_established
    @config.stub(:test_configuration, { "database" => "configured_test_db" }) do
      ActiveRecord::Base.stub(:connection_pool, -> { raise ActiveRecord::ConnectionNotEstablished }) do
        assert_equal "configured_test_db", @config.database
      end
    end
  end

  def test_except_tables_default_is_empty_hash
    assert_equal({}, @config.except_tables)
  end

  def test_preload_fixtures_is_disabled_by_default
    refute @config.preload_fixtures
  end

  def test_except_tables_can_be_set_with_hash
    @config.except_tables = {
      "schema_migrations" => {},
      "locales" => { cached: true }
    }
    assert_equal({ "schema_migrations" => {}, "locales" => { cached: true } }, @config.except_tables)
  end

  def test_except_tables_rejects_non_hash_values
    assert_raises(ArgumentError) { @config.except_tables = ["schema_migrations"] }
  end

  def test_passthrough_default_is_false
    assert_equal false, @config.passthrough
  end

  def test_passthrough_can_be_set_to_enabled
    @config.passthrough = true
    assert_equal true, @config.passthrough
  end

  def test_passthrough_rejects_non_boolean_values
    assert_raises(ArgumentError) { @config.passthrough = :minimal }
    assert_raises(ArgumentError) { @config.passthrough = "minimal" }
  end

  def test_to_proxy_config_includes_passthrough
    @config.db_type = :mysql
    @config.passthrough = true

    proxy_config = @config.to_proxy_config

    assert_equal true, proxy_config[:passthrough]
  end
end

class TestModeConfigurationTest < Minitest::Test
  def setup
    @config = Rewindly::Rails::Configuration.new
  end

  def test_legacy_mode_includes_tagged_and_untagged_tests
    with_test_mode(nil) do |config|
      assert_equal :all, config.test_mode
      refute config.split_tests?
      assert config.include_test?(rewindly: true)
      assert config.include_test?(rewindly: false)
    end
  end

  def test_direct_mode_disables_proxy_even_when_explicitly_enabled
    with_test_mode("direct") do |config|
      config.enabled = true
      config.preload_fixtures = true
      assert config.split_tests?
      assert config.direct_tests?
      refute config.enabled?
      assert config.include_test?(rewindly: false)
      refute config.include_test?(rewindly: true)

      Rewindly::Rails.stub(:configuration, config) do
        assert Rewindly::Rails.transactional_tests?
        refute Rewindly::Rails::FixtureLifecycle.enabled?
      end
    end
  end

  def test_proxy_mode_includes_only_tagged_tests_and_uses_rewindly_cleanup
    with_test_mode("proxy") do |config|
      config.enabled = true
      assert config.proxy_tests?
      assert config.enabled?
      assert config.include_test?(rewindly: true)
      refute config.include_test?(rewindly: false)

      Rewindly::Rails.stub(:configuration, config) do
        refute Rewindly::Rails.transactional_tests?
        config.passthrough = true
        assert Rewindly::Rails.transactional_tests?
      end
    end
  end

  def test_test_mode_is_fixed_when_configuration_is_created
    with_test_mode("direct") do |config|
      ENV["REWINDLY_TEST_MODE"] = "proxy"
      assert config.direct_tests?
      refute config.respond_to?(:test_mode=)
    end
  end

  def test_invalid_test_mode_fails_before_starting_tests
    original = ENV.fetch("REWINDLY_TEST_MODE", nil)
    ENV["REWINDLY_TEST_MODE"] = "typo"

    error = assert_raises(ArgumentError) { Rewindly::Rails::Configuration.new }
    assert_match(/REWINDLY_TEST_MODE must be all, direct, or proxy/, error.message)
  ensure
    ENV["REWINDLY_TEST_MODE"] = original
  end

  private

  def with_test_mode(mode)
    original = ENV.fetch("REWINDLY_TEST_MODE", nil)
    ENV["REWINDLY_TEST_MODE"] = mode
    yield Rewindly::Rails::Configuration.new
  ensure
    ENV["REWINDLY_TEST_MODE"] = original
  end
end
