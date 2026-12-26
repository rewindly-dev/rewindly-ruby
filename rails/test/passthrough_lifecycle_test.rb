# frozen_string_literal: true

require "test_helper"
require "minitest/mock"
require "rewindly/rails/minitest"

class PassthroughLifecycleTest < Minitest::Test
  RecordingSession = Struct.new(:setup_completed_calls, :start_test_calls, :end_test_calls) do
    def setup_completed
      self.setup_completed_calls += 1
    end

    def start_test(name)
      start_test_calls << name
    end

    def end_test
      self.end_test_calls += 1
    end
  end

  def setup
    @original_session = Rewindly::Rails.instance_variable_get(:@session)
    @original_enabled = Rewindly::Rails.configuration.instance_variable_get(:@enabled)
    @original_passthrough = Rewindly::Rails.configuration.passthrough
    @session = RecordingSession.new(0, [], 0)
    Rewindly::Rails.configuration.enabled = true
    Rewindly::Rails.instance_variable_set(:@session, @session)
  end

  def teardown
    Rewindly::Rails.configuration.instance_variable_set(:@enabled, @original_enabled)
    Rewindly::Rails.configuration.passthrough = @original_passthrough
    Rewindly::Rails.instance_variable_set(:@session, @original_session)
  end

  def test_passthrough_skips_setup_completion_and_test_lifecycle
    Rewindly::Rails.configuration.passthrough = true
    assert exercise_lifecycle

    assert_equal 0, @session.setup_completed_calls
    assert_empty @session.start_test_calls
    assert_equal 0, @session.end_test_calls
  end

  def test_tracking_mode_keeps_setup_and_test_lifecycle
    Rewindly::Rails.configuration.passthrough = false
    exercise_lifecycle

    assert_equal 1, @session.setup_completed_calls
    assert_equal ["example"], @session.start_test_calls
    assert_equal 1, @session.end_test_calls
  end

  def test_tracking_start_uses_the_start_request_as_the_connection_check
    Rewindly::Rails.configuration.passthrough = false

    Rewindly::Rails.stub(:ensure_connected, -> { flunk "unexpected status polling" }) do
      Rewindly::Rails.start_test("example")
    end

    assert_equal ["example"], @session.start_test_calls
  end

  def test_tracking_start_reconnects_and_retries_after_precondition_failure
    Rewindly::Rails.configuration.passthrough = false
    calls = []
    session = RecordingSession.new(0, [], 0)
    session.define_singleton_method(:start_test) do |name|
      calls << name
      raise Rewindly::SessionError.new("not connected", status: 412) if calls.one?
    end
    Rewindly::Rails.instance_variable_set(:@session, session)

    reconnects = 0
    Rewindly::Rails.stub(:reconnect_active_record, -> { reconnects += 1 }) do
      Rewindly::Rails.start_test("example")
    end

    assert_equal 1, session.setup_completed_calls
    assert_equal 1, reconnects
    assert_equal %w[example example], calls
  end

  def test_nested_tracking_is_local_to_the_session_and_thread_and_cleared_on_failure
    Rewindly::Rails.configuration.passthrough = false
    outer = Minitest::Test.new("outer")
    inner = Minitest::Test.new("inner")
    outer.before_setup
    assert inner.send(:rewindly_nested_plain_test?)
    refute Thread.new { inner.send(:rewindly_nested_plain_test?) }.value
    Rewindly::Rails.stub(:session, Object.new) { refute inner.send(:rewindly_nested_plain_test?) }

    Rewindly::Rails.stub(:end_test, -> { raise Rewindly::SessionError, "cleanup failed" }) do
      assert_raises(Rewindly::SessionError) { outer.after_teardown }
    end
    refute inner.send(:rewindly_nested_plain_test?)
  end

  def test_fixture_hook_uses_end_response
    events = []
    response = { restore_tables: ["profiles"], restore_all_dependents: false }
    test = fixture_hook_harness(events)

    run_fixture_teardown(test, events, response)

    assert_equal(
      [:super, :end, [:restore_tables, response], [:restore, ["profiles"]]],
      events
    )
  end

  private

  def run_fixture_teardown(test, events, response)
    lifecycle = Rewindly::Rails::FixtureLifecycle
    lifecycle.stub(:enabled?, true) do
      Rewindly::Rails.stub(:end_test, lambda {
        events << :end
        response
      }) do
        discover = lambda do |result|
          events << [:restore_tables, result]
          ["profiles"]
        end
        lifecycle.stub(:restore_tables, discover) do
          lifecycle.stub(:restore!, ->(tables) { events << [:restore, tables] }) { test.after_teardown }
        end
      end
    end
  end

  def fixture_hook_harness(events)
    klass = Class.new do
      define_method(:after_teardown) { events << :super }
      prepend Rewindly::Rails::MinitestHooks
    end
    klass.new.tap { |test| test.instance_variable_set(:@rewindly_test_started, true) }
  end

  def exercise_lifecycle
    yielded = false
    Rewindly::Rails.stub(:reconnect_active_record, nil) do
      Rewindly::Rails.setup { yielded = true }
      Rewindly::Rails.start_test("example")
      Rewindly::Rails.end_test
    end
    yielded
  end
end
