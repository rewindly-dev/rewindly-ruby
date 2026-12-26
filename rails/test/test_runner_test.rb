# frozen_string_literal: true

require "test_helper"
require "rewindly/rails/test_runner"
require "open3"
require "tmpdir"
require "rbconfig"
require "json"
require "stringio"

class TestRunnerTest < Minitest::Test
  def test_runs_two_fresh_processes_sequentially_and_preserves_arguments
    with_command do |script, log|
      output, status = run_command(script, log, "space in argument", "literal $(touch nope); &")

      assert status.success?, output
      events = File.readlines(log).map { |line| JSON.parse(line) }
      assert_equal(%w[direct proxy], events.map { |event| event.fetch("mode") })
      refute_equal events[0].fetch("pid"), events[1].fetch("pid")
      events.each do |event|
        assert_equal ["space in argument", "literal $(touch nope); &"], event.fetch("arguments")
        assert event.fetch("previous_finished"), "partitions overlapped"
      end
    end
  end

  def test_runs_proxy_partition_after_a_direct_test_failure_and_reports_failure
    with_command do |script, log|
      output, status = run_command(script, log, env: { "DIRECT_EXIT" => "7" })

      assert_equal 7, status.exitstatus, output
      assert_equal(%w[direct proxy], File.readlines(log).map { |line| JSON.parse(line).fetch("mode") })
    end
  end

  def test_reports_proxy_failure
    with_command do |script, log|
      output, status = run_command(script, log, env: { "PROXY_EXIT" => "9" })

      assert_equal 9, status.exitstatus, output
    end
  end

  def test_does_not_start_another_partition_after_a_signal
    with_command do |script, log|
      output, status = run_command(script, log, env: { "DIRECT_SIGNAL" => "TERM" })

      assert_equal 143, status.exitstatus, output
      assert_equal(["direct"], File.readlines(log).map { |line| JSON.parse(line).fetch("mode") })
    end
  end

  def test_missing_command_reports_failure
    output, status = Open3.capture2e(RbConfig.ruby, "-Ilib", "exe/rewindly-test", "/rewindly-missing-test-command")

    assert_equal 127, status.exitstatus, output
  end

  def test_help_and_missing_arguments
    output = StringIO.new
    runner = Rewindly::Rails::TestRunner.new(output: output)

    assert_equal 0, runner.run(["--help"])
    assert_includes output.string, "bin/rails test"
    assert_equal 64, runner.run([])
  end

  def test_mode_is_overridden_only_in_child_processes
    original = ENV.fetch("REWINDLY_TEST_MODE", nil)
    ENV["REWINDLY_TEST_MODE"] = "all"

    with_command do |script, log|
      _, status = run_command(script, log)
      assert status.success?
      assert_equal(%w[direct proxy], File.readlines(log).map { |line| JSON.parse(line).fetch("mode") })
      assert_equal "all", ENV.fetch("REWINDLY_TEST_MODE")
    end
  ensure
    ENV["REWINDLY_TEST_MODE"] = original
  end

  private

  def run_command(script, log, *arguments, env: {})
    Open3.capture2e(env, RbConfig.ruby, "-Ilib", "exe/rewindly-test", "--", RbConfig.ruby, script, log, *arguments)
  end

  def with_command
    Dir.mktmpdir("rewindly-runner") do |directory|
      script = File.join(directory, "command.rb")
      log = File.join(directory, "events.jsonl")
      File.write(script, <<~'RUBY')
        require "json"
        log = ARGV.shift
        mode = ENV.fetch("REWINDLY_TEST_MODE")
        marker = "#{log}.running"
        previous_finished = !File.exist?(marker)
        File.write(marker, mode)
        File.open(log, "a") do |file|
          file.puts JSON.generate(mode: mode, pid: Process.pid, arguments: ARGV, previous_finished: previous_finished)
        end
        Process.kill(ENV.fetch("DIRECT_SIGNAL"), Process.pid) if mode == "direct" && ENV["DIRECT_SIGNAL"]
        File.delete(marker)
        exit ENV.fetch("#{mode.upcase}_EXIT", "0").to_i
      RUBY
      yield script, log
    end
  end
end
