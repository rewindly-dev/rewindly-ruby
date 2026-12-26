# frozen_string_literal: true

require "test_helper"
require "json"
require "open3"
require "tmpdir"

module RSpecSelectionSupport
  Result = Struct.new(:events, :output, :status, keyword_init: true)

  HARNESS = <<~RUBY
    require 'json'
    require 'rspec/core'
    require 'rewindly/rails'
    require 'active_support/core_ext/class/attribute'

    def record(event, *details)
      File.open(ENV.fetch('REWINDLY_EVENT_LOG'), 'a') { |file| file.puts JSON.generate([event, *details]) }
    end

    Rewindly::Rails.configure do |configuration|
      configuration.enabled = ENV.fetch('REWINDLY_ENABLED') == 'true'
      configuration.passthrough = ENV.fetch('REWINDLY_PASSTHROUGH') == 'true'
    end

    class << Rewindly::Rails
      def start
        record('start')
        @session = Object.new
        raise 'start failed' if ENV['REWINDLY_FAILURE'] == 'start'
      end

      def reconnect_active_record
        record('reconnect')
        raise 'reconnect failed' if ENV['REWINDLY_FAILURE'] == 'reconnect'
      end

      def stop
        record('stop')
        @session = nil
      end

      def start_test(name)
        record('start_test', name)
        raise 'start_test failed' if ENV['REWINDLY_FAILURE'] == 'start_test'
      end

      def end_test
        record('end_test')
      end
    end

    # Match rspec-rails copying the global fixture setting into example groups
    # during inclusion, without needing a Rails application or a database.
    module RecordingFixtureSupport
      def self.included(group)
        group.class_attribute :use_transactional_tests
        group.use_transactional_tests = RSpec.configuration.use_transactional_fixtures
      end
    end

    RSpec.configure do |config|
      config.add_setting :use_transactional_fixtures
      config.fail_if_no_examples = ENV.fetch('REWINDLY_FAIL_IF_NO_EXAMPLES') == 'true'
      config.use_transactional_fixtures = case ENV.fetch('REWINDLY_FIXTURES')
      when 'helper' then Rewindly::Rails.transactional_tests?
      when 'true' then true
      else false
      end
      config.include RecordingFixtureSupport
      config.before(:suite) { record('suite_setup') }
      config.after(:suite) { record('suite_teardown') }
      config.before(:each) do |example|
        record('setup', example.description, self.class.use_transactional_tests)
        raise 'setup failed' if ENV['REWINDLY_FAILURE'] == 'setup'
      end
      config.after(:each) do |example|
        record('teardown', example.description)
        raise 'teardown failed' if ENV['REWINDLY_FAILURE'] == 'teardown'
      end
    end

    # Load after user suite hooks to verify proxy connection precedes them and
    # that shutdown waits for their teardown.
    require 'rewindly/rails/rspec'
  RUBY

  SPECS = <<~RUBY
    RSpec.describe 'direct group' do
      before(:context) { record('context_setup', 'direct') }
      after(:context) { record('context_teardown', 'direct') }
      it('direct smoke', :smoke) { record('body', 'direct smoke') }
      it('direct other') { record('body', 'direct other') }
    end

    RSpec.describe 'proxy group', :rewindly do
      before(:context) { record('context_setup', 'proxy') }
      after(:context) { record('context_teardown', 'proxy') }
      it('proxy smoke', :smoke) { record('body', 'proxy smoke') }
      it('proxy other') { record('body', 'proxy other') }

      context 'explicit opt out', rewindly: false do
        it('opted out') { record('body', 'opted out') }
      end
    end

    RSpec.describe 'individual annotation' do
      it('individual proxy', :rewindly) { record('body', 'individual proxy') }
    end
  RUBY

  private

  def run_spec(mode:, spec: SPECS, args: [], selector: "", enabled: true, fixtures: "helper",
               passthrough: false, failure: nil, fail_if_no_examples: false)
    Dir.mktmpdir("rewindly-rspec-selection") do |directory|
      harness_path = File.join(directory, "harness.rb")
      spec_path = File.join(directory, "selection_spec.rb")
      log_path = File.join(directory, "events.jsonl")
      File.write(harness_path, HARNESS)
      File.write(spec_path, spec)
      stdout, stderr, status = Open3.capture3(
        {
          "REWINDLY_TEST_MODE" => mode,
          "REWINDLY_EVENT_LOG" => log_path,
          "REWINDLY_ENABLED" => enabled.to_s,
          "REWINDLY_FIXTURES" => fixtures,
          "REWINDLY_FAIL_IF_NO_EXAMPLES" => fail_if_no_examples.to_s,
          "REWINDLY_PASSTHROUGH" => passthrough.to_s,
          "REWINDLY_FAILURE" => failure,
          "RUBYOPT" => ENV.fetch("RUBYOPT", nil)
        },
        RbConfig.ruby, "-S", "rspec", "--require", harness_path,
        "--format", "progress", "--order", "defined", *args, "#{spec_path}#{selector}",
        chdir: File.expand_path("..", __dir__)
      )
      recorded = File.exist?(log_path) ? File.readlines(log_path).map { |line| JSON.parse(line) } : []
      Result.new(events: recorded, output: stdout + stderr, status: status)
    end
  end

  def assert_success(result)
    assert result.status.success?, result.output
  end

  def events(result, name)
    result.events.select { |event| event.first == name }
  end

  def bodies(result)
    events(result, "body").map(&:last)
  end

  def lifecycle(result)
    result.events.select { |event| %w[start reconnect start_test end_test stop].include?(event.first) }
  end

  def assert_order(result, *expected)
    cursor = 0
    expected.each do |event|
      index = (cursor...result.events.size).find { |i| result.events[i] == event }
      refute_nil index, "Missing ordered event #{event.inspect} in #{result.events.inspect}"
      cursor = index + 1
    end
  end
end

class RSpecSelectionTest < Minitest::Test
  include RSpecSelectionSupport

  def test_direct_partition_uses_transactional_fixtures_without_rewindly_lifecycle
    result = run_spec(mode: "direct")

    assert_success result
    assert_equal ["direct smoke", "direct other", "opted out"], bodies(result)
    assert_empty lifecycle(result)
    assert(result.events.select { |event| event.first == "setup" }.all? { |event| event.last == true })
    # The inherited group's context hooks run only because its opted-out
    # nested example belongs to this partition.
    assert_equal %w[direct proxy], events(result, "context_setup").map(&:last)
  end

  def test_proxy_partition_inherits_group_tags_and_reuses_one_suite_connection
    result = run_spec(mode: "proxy")

    assert_success result
    assert_equal ["proxy smoke", "proxy other", "individual proxy"], bodies(result)
    assert_equal ["proxy"], events(result, "context_setup").map(&:last)
    assert_equal ["proxy"], events(result, "context_teardown").map(&:last)
    assert_equal 1, events(result, "start").size
    assert_equal 1, events(result, "reconnect").size
    assert_equal 3, events(result, "start_test").size
    assert_equal 3, events(result, "end_test").size
    assert_equal 1, events(result, "stop").size
    assert(result.events.select { |event| event.first == "setup" }.all? { |event| event.last == false })
    assert_equal %w[start reconnect suite_setup], result.events.first(3).map(&:first)
    assert_equal %w[suite_teardown stop], result.events.last(2).map(&:first)
    assert_order result, ["start_test", "proxy group proxy smoke"], ["setup", "proxy smoke", false],
                 ["body", "proxy smoke"], ["teardown", "proxy smoke"], ["end_test"]
  end

  def test_default_mode_preserves_all_examples_through_proxy
    result = run_spec(mode: nil)

    assert_success result
    assert_equal 6, bodies(result).size
    assert_equal 6, events(result, "start_test").size
    assert_equal 6, events(result, "end_test").size
    assert_equal 1, events(result, "reconnect").size
  end

  def test_partitions_compose_with_user_inclusion_tags
    { "direct" => ["direct smoke"], "proxy" => ["proxy smoke"] }.each do |mode, selected|
      result = run_spec(mode: mode, args: ["--tag", "smoke"])

      assert_success result
      assert_equal selected, bodies(result)
    end
  end

  def test_partitions_compose_with_user_exclusion_tags
    { "direct" => ["direct other", "opted out"],
      "proxy" => ["proxy other", "individual proxy"] }.each do |mode, selected|
      result = run_spec(mode: mode, args: ["--tag", "~smoke"])

      assert_success result
      assert_equal selected, bodies(result)
    end
  end

  def test_explicit_rewindly_tag_cannot_run_proxy_examples_in_direct_process
    result = run_spec(mode: "direct", args: ["--tag", "rewindly"])

    assert_success result
    assert_empty bodies(result)
    assert_empty lifecycle(result)
    assert_empty events(result, "context_setup")
    assert_empty events(result, "context_teardown")
  end

  def test_excluding_rewindly_cannot_run_direct_examples_in_proxy_process
    result = run_spec(mode: "proxy", args: ["--tag", "~rewindly"])

    assert_success result
    assert_empty bodies(result)
    assert_empty lifecycle(result)
  end

  def test_explicit_example_name_cannot_cross_partition
    { "direct" => "proxy smoke", "proxy" => "direct smoke" }.each do |mode, description|
      result = run_spec(mode: mode, args: ["--example", description])

      assert_success result
      assert_empty bodies(result)
      assert_empty lifecycle(result)
      assert_empty events(result, "context_setup")
      assert_empty events(result, "context_teardown")
    end
  end

  def test_line_and_id_selectors_cannot_cross_partition
    proxy_line = SPECS.lines.index { |line| line.include?("it('proxy smoke'") } + 1
    direct_line = SPECS.lines.index { |line| line.include?("it('direct smoke'") } + 1
    {
      "direct" => [":#{proxy_line}", "[2:1]"],
      "proxy" => [":#{direct_line}", "[1:1]"]
    }.each do |mode, selectors|
      selectors.each do |selector|
        result = run_spec(mode: mode, selector: selector)

        assert_success result
        assert_empty bodies(result)
        assert_empty lifecycle(result)
        assert_empty events(result, "context_setup")
      end
    end
  end

  def test_matching_line_and_id_selectors_still_work
    proxy_line = SPECS.lines.index { |line| line.include?("it('proxy smoke'") } + 1
    [":#{proxy_line}", "[2:1]"].each do |selector|
      result = run_spec(mode: "proxy", selector: selector)

      assert_success result
      assert_equal ["proxy smoke"], bodies(result)
    end
  end

  def test_tags_derived_after_integration_load_are_selected_correctly
    spec = <<~RUBY
      RSpec.configure do |config|
        config.define_derived_metadata(:special) { |metadata| metadata[:rewindly] = true }
      end
      RSpec.describe 'derived metadata' do
        it('derived proxy', :special) { record('body', 'derived proxy') }
        it('ordinary direct') { record('body', 'ordinary direct') }
      end
    RUBY

    { "direct" => ["ordinary direct"], "proxy" => ["derived proxy"] }.each do |mode, selected|
      result = run_spec(mode: mode, spec: spec)

      assert_success result
      assert_equal selected, bodies(result)
    end
  end

  def test_existing_conditional_metadata_is_preserved
    spec = <<~RUBY
      RSpec.describe 'conditional metadata' do
        it('conditional proxy', :rewindly, if: true) { record('body', 'conditional proxy') }
        it('conditional direct', unless: false) { record('body', 'conditional direct') }
        it('false proxy', :rewindly, if: false) { raise 'must not run' }
        it('false direct', if: false) { raise 'must not run' }
        it('unless proxy', :rewindly, unless: true) { raise 'must not run' }
        it('unless direct', unless: true) { raise 'must not run' }
      end
    RUBY

    { "direct" => ["conditional direct"], "proxy" => ["conditional proxy"] }.each do |mode, selected|
      result = run_spec(mode: mode, spec: spec)

      assert_success result
      assert_equal selected, bodies(result)
    end
  end

  def test_explicit_focus_filter_cannot_cross_partition
    spec = <<~RUBY
      RSpec.describe 'focus' do
        it('focused direct', :focus) { record('body', 'focused direct') }
        it('ordinary proxy', :rewindly) { record('body', 'ordinary proxy') }
      end
    RUBY
    result = run_spec(mode: "proxy", spec: spec, args: ["--tag", "focus"])

    assert_success result
    assert_empty bodies(result)
    assert_empty lifecycle(result)
  end
end

class RSpecEmptyPartitionTest < Minitest::Test
  include RSpecSelectionSupport

  def test_empty_proxy_partition_does_not_start_or_disconnect
    result = run_spec(mode: "proxy", spec: "RSpec.describe('direct') { it('only direct') {} }\n")

    assert_success result
    assert_empty lifecycle(result)
    assert_empty events(result, "setup")
  end

  def test_empty_proxy_partition_cleans_up_after_failed_seed_loading
    result = run_spec(mode: "proxy", spec: <<~RUBY)
      RSpec.configure do |config|
        config.before(:suite) { Rewindly::Rails.setup { raise "seed failed" } }
      end
      RSpec.describe("direct") { it("only direct") {} }
    RUBY

    refute result.status.success?
    assert_includes result.output, "seed failed"
    assert_equal %w[start reconnect stop], lifecycle(result).map(&:first)
  end

  def test_empty_proxy_partition_keeps_a_preexisting_daemon
    result = run_spec(mode: "proxy", spec: <<~RUBY)
      Rewindly::Rails.instance_variable_set(:@daemon, Object.new)
      Rewindly::Rails.define_singleton_method(:stop_session) { record("stop_session") }
      RSpec.configure { |config| config.before(:suite) { Rewindly::Rails.start } }
      RSpec.describe("direct") { it("only direct") {} }
    RUBY

    assert_success result
    assert_equal 1, events(result, "stop_session").size
    assert_empty events(result, "stop")
  end

  def test_intentionally_empty_file_partition_succeeds_with_fail_if_no_examples
    {
      "direct" => "RSpec.describe('proxy', :rewindly) { it('only proxy') {} }\n",
      "proxy" => "RSpec.describe('direct') { it('only direct') {} }\n"
    }.each do |mode, spec|
      result = run_spec(mode: mode, spec: spec, fail_if_no_examples: true)

      assert_success result
      assert_empty lifecycle(result)
      assert_empty events(result, "setup")
    end
  end

  def test_intentionally_empty_name_and_tag_partitions_succeed_with_fail_if_no_examples
    {
      "direct" => [["--example", "proxy smoke"], ["--tag", "rewindly"]],
      "proxy" => [["--example", "direct smoke"], ["--tag", "~rewindly"]]
    }.each do |mode, filter_sets|
      filter_sets.each do |args|
        result = run_spec(mode: mode, args: args, fail_if_no_examples: true)

        assert_success result
        assert_empty bodies(result)
        assert_empty lifecycle(result)
      end
    end
  end

  def test_intentionally_empty_line_and_id_partitions_succeed_with_fail_if_no_examples
    proxy_line = SPECS.lines.index { |line| line.include?("it('proxy smoke'") } + 1
    direct_line = SPECS.lines.index { |line| line.include?("it('direct smoke'") } + 1
    {
      "direct" => [":#{proxy_line}", "[2:1]"],
      "proxy" => [":#{direct_line}", "[1:1]"]
    }.each do |mode, selectors|
      selectors.each do |selector|
        result = run_spec(mode: mode, selector: selector, fail_if_no_examples: true)

        assert_success result
        assert_empty bodies(result)
        assert_empty lifecycle(result)
      end
    end
  end

  def test_intentionally_empty_dry_run_partition_succeeds_with_fail_if_no_examples
    result = run_spec(mode: "direct", args: ["--dry-run", "--tag", "rewindly"], fail_if_no_examples: true)

    assert_success result
    assert_empty result.events
  end

  def test_genuinely_unmatched_filters_still_fail_with_fail_if_no_examples
    %w[direct proxy].each do |mode|
      [["--example", "nonexistent example"], ["--tag", "nonexistent_tag"]].each do |args|
        result = run_spec(mode: mode, args: args, fail_if_no_examples: true)

        refute result.status.success?, result.output
        assert_empty bodies(result)
        assert_empty lifecycle(result)
      end
    end
  end

  def test_genuinely_empty_source_still_fails_with_fail_if_no_examples
    %w[all direct proxy].each do |mode|
      result = run_spec(mode: mode, spec: "RSpec.describe('empty') {}\n", fail_if_no_examples: true)

      refute result.status.success?, result.output
      assert_empty bodies(result)
      assert_empty lifecycle(result)
    end
  end

  def test_empty_partition_restores_fail_if_no_examples_even_when_suite_setup_fails
    ["", "RSpec.configure { |config| config.before(:suite) { raise 'suite setup failed' } }"].each do |suite_hook|
      spec = <<~RUBY
        #{suite_hook}
        at_exit { record('no_example_setting', RSpec.configuration.fail_if_no_examples) }
        RSpec.describe('proxy', :rewindly) { it('only proxy') {} }
      RUBY
      result = run_spec(mode: "direct", spec: spec, fail_if_no_examples: true)

      assert_equal suite_hook.empty?, result.status.success?, result.output
      assert_equal [["no_example_setting", true]], events(result, "no_example_setting")
      assert_empty lifecycle(result)
    end
  end
end

class RSpecLifecycleTest < Minitest::Test
  include RSpecSelectionSupport

  def test_disabled_proxy_partition_fails_before_user_hooks_and_examples
    result = run_spec(mode: "proxy", enabled: false)

    refute result.status.success?
    assert_includes result.output, "REWINDLY_TEST_MODE=proxy requires Rewindly to be enabled"
    assert_empty lifecycle(result)
    assert_empty bodies(result)
    assert_empty events(result, "suite_setup")
    assert_empty events(result, "setup")
  end

  def test_disabled_legacy_integration_leaves_lifecycle_alone
    result = run_spec(mode: nil, enabled: false)

    assert_success result
    assert_equal 6, bodies(result).size
    assert_empty lifecycle(result)
  end

  def test_transactional_fixture_configuration_is_checked_before_start
    result = run_spec(mode: "proxy", fixtures: "true")

    refute result.status.success?
    assert_includes result.output, "must be disabled"
    assert_empty lifecycle(result)
    assert_empty events(result, "setup")
  end

  def test_group_transactional_override_is_checked_before_start
    spec = <<~RUBY
      RSpec.describe 'override', :rewindly do
        self.use_transactional_tests = true
        it('transactional proxy') { raise 'must not run' }
      end
    RUBY
    result = run_spec(mode: "proxy", spec: spec)

    refute result.status.success?
    assert_includes result.output, "use_transactional_tests must be disabled for Rewindly example groups"
    assert_empty lifecycle(result)
    assert_empty events(result, "setup")
  end

  def test_transactional_fixtures_are_allowed_in_direct_and_passthrough
    [["direct", false], ["proxy", true]].each do |mode, passthrough|
      result = run_spec(mode: mode, fixtures: "true", passthrough: passthrough)

      assert_success result
      assert(result.events.select { |event| event.first == "setup" }.all? { |event| event.last == true })
    end
  end

  def test_setup_failure_still_ends_tracking_after_teardown
    result = run_spec(mode: "proxy", failure: "setup", args: ["--example", "proxy smoke"])

    refute result.status.success?
    assert_empty bodies(result)
    assert_order result, ["start_test", "proxy group proxy smoke"], ["setup", "proxy smoke", false],
                 ["teardown", "proxy smoke"], ["end_test"], ["suite_teardown"], ["stop"]
  end

  def test_example_failure_still_ends_tracking
    spec = <<~RUBY
      RSpec.describe 'failure', :rewindly do
        it('failing example') { record('body', 'failing example'); raise 'example failed' }
      end
    RUBY
    result = run_spec(mode: "proxy", spec: spec)

    refute result.status.success?
    assert_order result, ["body", "failing example"], ["teardown", "failing example"], ["end_test"], ["stop"]
  end

  def test_teardown_failure_still_ends_tracking
    result = run_spec(mode: "proxy", failure: "teardown", args: ["--example", "proxy smoke"])

    refute result.status.success?
    assert_order result, ["body", "proxy smoke"], ["teardown", "proxy smoke"], ["end_test"], ["stop"]
  end

  def test_start_test_failure_does_not_run_setup_or_end_unstarted_test
    result = run_spec(mode: "proxy", failure: "start_test", args: ["--example", "proxy smoke"])

    refute result.status.success?
    assert_equal 1, events(result, "start_test").size
    assert_empty events(result, "setup")
    assert_empty events(result, "end_test")
    assert_equal 1, events(result, "stop").size
  end

  def test_suite_start_failures_stop_the_partial_session
    %w[start reconnect].each do |failure|
      result = run_spec(mode: "proxy", failure: failure)

      refute result.status.success?
      assert_includes result.output, "#{failure} failed"
      assert_equal 1, events(result, "start").size
      assert_equal 1, events(result, "stop").size
      assert_empty events(result, "suite_setup")
      assert_empty events(result, "setup")
    end
  end
end
