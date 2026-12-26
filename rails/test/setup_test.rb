# frozen_string_literal: true

require "test_helper"
require "minitest/mock"

class SetupTest < Minitest::Test
  def teardown
    # Reset Rewindly::Rails state after each test
    Rewindly::Rails.instance_variable_set(:@session, nil)
    Rewindly::Rails.instance_variable_set(:@configuration, nil)
    Rewindly::Rails.instance_variable_set(:@setup_completed_session, nil)
  end

  def test_setup_runs_block_when_disabled
    Rewindly::Rails.configure do |config|
      config.enabled = false
    end

    block_called = false
    Rewindly::Rails.setup do
      block_called = true
    end

    assert block_called, "Setup block should be called even when disabled"
  end

  def test_setup_does_not_start_session_when_disabled
    Rewindly::Rails.configure do |config|
      config.enabled = false
    end

    Rewindly::Rails.setup do
      # seed code here
    end

    assert_nil Rewindly::Rails.instance_variable_get(:@session),
               "Session should not be created when disabled"
  end

  def test_setup_does_not_raise_when_disabled
    Rewindly::Rails.configure do |config|
      config.enabled = false
    end

    # Should not raise even though there's no daemon running
    assert_nothing_raised do
      Rewindly::Rails.setup do
        # seed code here
      end
    end
  end

  def test_proxy_mode_completes_setup_once_for_the_session
    with_proxy_session do |events|
      Rewindly::Rails.start_test("first")
      Rewindly::Rails.end_test
      Rewindly::Rails.start_test("second")
      Rewindly::Rails.end_test

      assert_equal [:setup_completed, %w[start first], :end, %w[start second], :end], events
    end
  end

  def test_explicit_seed_setup_precedes_completion_and_is_not_repeated_by_start
    with_proxy_session do |events|
      Rewindly::Rails.stub(:reconnect_active_record, nil) do
        Rewindly::Rails.setup { events << :seeds }
      end
      Rewindly::Rails.start_test("first")

      assert_equal [:seeds, :setup_completed, %w[start first]], events
    end
  end

  def test_failed_setup_does_not_start_tracking_and_can_be_retried
    with_proxy_session do |events|
      attempts = 0
      complete_setup = lambda do
        attempts += 1
        raise Rewindly::SessionError.new("setup failed", status: 412) if attempts == 1

        events << :setup_completed
      end

      Rewindly::Rails.session.stub(:setup_completed, complete_setup) do
        assert_raises(Rewindly::SessionError) { Rewindly::Rails.start_test("first") }
        assert_empty events
        Rewindly::Rails.start_test("retry")
      end
      assert_equal 2, attempts
      assert_equal [:setup_completed, %w[start retry]], events
    end
  end

  private

  def with_proxy_session
    original_mode = ENV.fetch("REWINDLY_TEST_MODE", nil)
    ENV["REWINDLY_TEST_MODE"] = "proxy"
    config = Rewindly::Rails::Configuration.new
    config.enabled = true
    Rewindly::Rails.instance_variable_set(:@configuration, config)
    ENV["REWINDLY_TEST_MODE"] = original_mode
    events = []
    session = Object.new
    session.define_singleton_method(:setup_completed) { events << :setup_completed }
    session.define_singleton_method(:start_test) { |name| events << ["start", name] }
    session.define_singleton_method(:end_test) { events << :end }
    Rewindly::Rails.instance_variable_set(:@session, session)
    yield events
  ensure
    ENV["REWINDLY_TEST_MODE"] = original_mode
  end

  def assert_nothing_raised
    yield
  rescue StandardError => e
    flunk "Expected no exception, but got #{e.class}: #{e.message}"
  end
end
