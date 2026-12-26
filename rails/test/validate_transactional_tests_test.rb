# frozen_string_literal: true

require "test_helper"

class ValidateTransactionalTestsTest < Minitest::Test
  def teardown
    return unless @stub_parent

    @stub_parent.send(:remove_const, @stub_name)
    @stub_parent.const_set(@stub_name, @original) if @had_original
  end

  def test_raises_error_when_rspec_transactional_fixtures_enabled
    # Stub RSpec with transactional fixtures enabled
    rspec_config = Struct.new(:use_transactional_fixtures).new(true)
    rspec_module = Module.new do
      define_singleton_method(:configuration) { rspec_config }
    end
    stub_constant(Object, :RSpec, rspec_module)

    error = assert_raises(Rewindly::Rails::ConfigurationError) do
      Rewindly::Rails.validate_transactional_tests!(:rspec)
    end

    assert_match(/use_transactional_tests.*must be disabled/i, error.message)
    assert_match(/config\.use_transactional_fixtures = false/, error.message)
  end

  def test_does_not_raise_when_rspec_transactional_fixtures_disabled
    # Stub RSpec with transactional fixtures disabled
    rspec_config = Struct.new(:use_transactional_fixtures).new(false)
    rspec_module = Module.new do
      define_singleton_method(:configuration) { rspec_config }
    end
    stub_constant(Object, :RSpec, rspec_module)

    # Should not raise
    Rewindly::Rails.validate_transactional_tests!(:rspec)
  end

  def test_raises_error_when_minitest_transactional_tests_enabled
    # Stub ActiveSupport::TestCase with transactional tests enabled
    test_case = Class.new
    test_case.define_singleton_method(:use_transactional_tests) { true }
    stub_constant(ActiveSupport, :TestCase, test_case)

    error = assert_raises(Rewindly::Rails::ConfigurationError) do
      Rewindly::Rails.validate_transactional_tests!(:minitest)
    end

    assert_match(/use_transactional_tests.*must be disabled/i, error.message)
    assert_match(/self\.use_transactional_tests = false/, error.message)
  end

  def test_does_not_raise_when_minitest_transactional_tests_disabled
    # Stub ActiveSupport::TestCase with transactional tests disabled
    test_case = Class.new
    test_case.define_singleton_method(:use_transactional_tests) { false }
    stub_constant(ActiveSupport, :TestCase, test_case)

    # Should not raise
    Rewindly::Rails.validate_transactional_tests!(:minitest)
  end

  def test_does_not_raise_for_unknown_framework
    # Unknown framework should not raise
    Rewindly::Rails.validate_transactional_tests!(:unknown)
  end

  def test_skips_validation_when_passthrough_enabled
    # Enable passthrough mode
    original_passthrough = Rewindly::Rails.configuration.passthrough
    Rewindly::Rails.configuration.passthrough = true

    # Stub RSpec with transactional fixtures enabled
    rspec_config = Struct.new(:use_transactional_fixtures).new(true)
    rspec_module = Module.new do
      define_singleton_method(:configuration) { rspec_config }
    end
    stub_constant(Object, :RSpec, rspec_module)

    # Should not raise because passthrough mode skips validation
    Rewindly::Rails.validate_transactional_tests!(:rspec)
  ensure
    Rewindly::Rails.configuration.passthrough = original_passthrough
  end

  private

  def stub_constant(parent, name, value)
    @stub_parent = parent
    @stub_name = name
    @had_original = parent.const_defined?(name, false)
    @original = parent.send(:remove_const, name) if @had_original
    parent.const_set(name, value)
  end
end
