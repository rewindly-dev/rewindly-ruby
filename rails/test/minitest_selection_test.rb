# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "open3"
require "tmpdir"

class MinitestSelectionTest < Minitest::Test
  SUITE = File.expand_path("fixtures/minitest_selection/suite.rb", __dir__)

  def test_direct_partition_keeps_rails_transactions_and_never_uses_proxy
    result = run_suite("direct", preload: true)
    assert result[:status].success?, result[:output]

    assert_equal(
      [
        ["InheritedSelectionTest", "test_direct"],
        ["MixedSelectionTest", "test_direct"],
        ["PlainSelectionTest", "test_plain_direct"],
        ["SiblingSelectionTest", "test_direct"],
        ["SiblingSelectionTest", "test_sibling_direct"]
      ],
      test_events(result).sort
    )
    assert(fixture_events(result).all? { |event| event.last == true })
    refute(result[:events].any? { |event| %w[daemon session reconnect start end stop].include?(event.first) })
  end

  def test_proxy_partition_inherits_tags_without_mutating_siblings_and_reuses_session
    result = run_suite("proxy")
    assert result[:status].success?, result[:output]

    assert_equal(
      [
        ["ClassSelectionTest", "test_class_tagged"],
        ["InheritedClassSelectionTest", "test_class_tagged"],
        ["InheritedClassSelectionTest", "test_inherited_class_tagged"],
        ["InheritedSelectionTest", "test_child_tagged"],
        ["InheritedSelectionTest", "test_explicit"],
        ["InheritedSelectionTest", "test_tagged"],
        ["MixedSelectionTest", "test_explicit"],
        ["MixedSelectionTest", "test_tagged"],
        ["PlainSelectionTest", "test_plain_tagged"],
        ["SiblingSelectionTest", "test_explicit"],
        ["SiblingSelectionTest", "test_tagged"]
      ],
      test_events(result).sort
    )
    assert(fixture_events(result).all? { |event| event.last == false })
    assert_equal ["loaded"], result[:events].first
    assert_equal 1, event_count(result, "daemon")
    assert_equal 1, event_count(result, "session")
    assert_equal 1, event_count(result, "reconnect")
    assert_equal 11, event_count(result, "start")
    assert_equal 11, event_count(result, "end")
    assert_equal 1, event_count(result, "stop")
    assert_tracking_order(result)
  end

  def test_legacy_mode_keeps_running_all_tests
    result = run_suite("all")
    assert result[:status].success?, result[:output]
    assert_equal 16, test_events(result).size
    assert_equal ["daemon"], result[:events].first
    assert_equal 1, event_count(result, "daemon")
    assert_equal 1, event_count(result, "reconnect")
    assert_equal 16, event_count(result, "end")
  end

  def test_name_filter_intersects_annotations
    result = run_suite("proxy", args: ["-n", "MixedSelectionTest#test_tagged"])
    assert result[:status].success?, result[:output]
    assert_equal [["MixedSelectionTest", "test_tagged"]], test_events(result)
  end

  def test_plain_minitest_subclass_uses_proxy_when_rails_classes_are_loaded
    result = run_suite("proxy", args: ["-n", "PlainSelectionTest#test_plain_tagged"])
    assert result[:status].success?, result[:output]
    assert_equal [["PlainSelectionTest", "test_plain_tagged"]], test_events(result)
    assert_equal 1, event_count(result, "session")
    assert_equal 1, event_count(result, "reconnect")
    assert_equal 1, event_count(result, "start")
    assert_equal 1, event_count(result, "end")
    assert_tracking_order(result)
  end

  def test_plain_minitest_fixture_preload_reports_unsupported_configuration
    result = run_suite("proxy", args: ["-n", "PlainSelectionTest#test_plain_tagged"], preload: true)
    refute result[:status].success?
    assert_includes result[:output], "disable preload_fixtures for plain Minitest tests"
    assert_empty test_events(result)
    assert_equal 0, event_count(result, "session")
  end

  def test_empty_named_partition_succeeds_without_a_daemon
    result = run_suite("proxy", args: ["-n", "MixedSelectionTest#test_direct"])
    assert result[:status].success?, result[:output]
    assert_empty test_events(result)
    assert_equal 0, event_count(result, "daemon")
    assert_equal 0, event_count(result, "stop")
  end

  def test_globally_unmatched_name_filter_fails
    %w[direct proxy].each do |mode|
      result = run_suite(mode, args: ["-n", "test_missing"])
      refute result[:status].success?, result[:output]
      assert_empty test_events(result)
      assert_equal 0, event_count(result, "daemon")
    end
  end

  def test_empty_proxy_partition_does_not_run_forced_process_worker_setup
    result = run_suite("proxy", args: ["-n", "MixedSelectionTest#test_direct"], processes: true)
    assert result[:status].success?, result[:output]
    assert_empty test_events(result)
    assert_equal 0, event_count(result, "worker_setup")
    assert_equal 0, event_count(result, "worker_seed")
    assert_equal 0, event_count(result, "daemon")
  end

  def test_forced_empty_workers_preserve_an_unmatched_filter_failure
    result = run_suite("proxy", args: ["-n", "test_missing"], processes: true)
    refute result[:status].success?, result[:output]
    assert_equal 0, event_count(result, "worker_setup")
    assert_equal 0, event_count(result, "daemon")
  end

  def test_exclude_filter_can_leave_an_empty_proxy_partition
    result = run_suite("proxy", args: ["-e", "/tagged|explicit/"])
    assert result[:status].success?, result[:output]
    assert_empty test_events(result)
    assert_equal 0, event_count(result, "daemon")
  end

  def test_rails_line_filters_intersect_partition_without_starting_empty_proxy
    line = File.readlines(SUITE).index { |content| content.include?('test "direct" do') } + 1
    direct = run_suite("direct", line: line)
    proxy = run_suite("proxy", line: line)
    assert direct[:status].success?, direct[:output]
    assert proxy[:status].success?, proxy[:output]
    assert_equal 3, test_events(direct).length
    assert_empty test_events(proxy)
    assert_equal 0, event_count(proxy, "daemon")
  end

  def test_disabled_proxy_is_an_explicit_configuration_error
    result = run_suite("proxy", disabled: true)
    refute result[:status].success?
    assert_includes result[:output], "REWINDLY_TEST_MODE=proxy requires Rewindly to be enabled"
    assert_equal 0, event_count(result, "daemon")
    assert_empty test_events(result)
  end

  def test_teardown_failure_still_ends_tracking_after_fixture_teardown
    result = run_suite("proxy", args: ["-n", "MixedSelectionTest#test_tagged"], teardown_failure: true)
    refute result[:status].success?
    assert_includes result[:output], "teardown failed"
    assert_equal 1, event_count(result, "end")
    assert_equal 1, event_count(result, "stop")
    assert_tracking_order(result)
  end

  def test_proxy_thread_parallelization_fails_before_starting_a_daemon
    result = run_suite("proxy", threads: true)
    refute result[:status].success?
    assert_includes result[:output], "Rewindly proxy tests require process parallelization"
    assert_equal 0, event_count(result, "daemon")
  end

  def test_fixture_teardown_failure_still_ends_tracking
    result = run_suite("proxy", args: ["-n", "MixedSelectionTest#test_tagged"], fixture_teardown_failure: true)
    refute result[:status].success?
    assert_includes result[:output], "fixture teardown failed"
    assert_equal 1, event_count(result, "end")
    assert_tracking_order(result)
  end

  private

  def run_suite(mode, args: [], preload: false, disabled: false, teardown_failure: false, fixture_teardown_failure: false, threads: false, processes: false, line: nil)
    Dir.mktmpdir("rewindly-minitest-selection") do |directory|
      events_path = File.join(directory, "events.jsonl")
      env = {
        "REWINDLY_TEST_MODE" => mode,
        "REWINDLY_SELECTION_EVENTS" => events_path,
        "REWINDLY_SELECTION_PRELOAD" => preload ? "1" : nil,
        "REWINDLY_SELECTION_DISABLED" => disabled ? "1" : nil,
        "REWINDLY_SELECTION_TEARDOWN_FAILURE" => teardown_failure ? "1" : nil,
        "REWINDLY_SELECTION_FIXTURE_TEARDOWN_FAILURE" => fixture_teardown_failure ? "1" : nil,
        "REWINDLY_SELECTION_THREADS" => threads ? "1" : nil,
        "REWINDLY_SELECTION_PROCESSES" => processes ? "1" : nil,
        "REWINDLY_SELECTION_LINE" => line&.to_s,
        "PARALLEL_WORKERS" => processes ? "2" : nil,
        "RAILS_ENV" => nil,
        "MT_NO_PLUGINS" => "1"
      }
      output, status = Open3.capture2e(env, RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), SUITE, *args)
      events = File.exist?(events_path) ? File.readlines(events_path).map { |event| JSON.parse(event) } : []
      { output: output, status: status, events: events }
    end
  end

  def test_events(result)
    result[:events].select { |event| event.first == "test" }.map { |event| event.drop(1) }
  end

  def fixture_events(result)
    result[:events].select { |event| event.first == "fixtures" }
  end

  def event_count(result, name)
    result[:events].count { |event| event.first == name }
  end

  def assert_tracking_order(result)
    full_events = result[:events]
    events = full_events.map(&:first)
    events.each_index.select { |index| events[index] == "start" }.each do |index|
      if full_events[index][1].start_with?("test_plain_")
        assert_equal %w[start setup test teardown end], events[index, 5]
        next
      end
      assert_equal "fixtures", events[index - 1]
      assert_equal %w[start setup test teardown fixture_teardown end], events[index, 6]
    end
  end
end
