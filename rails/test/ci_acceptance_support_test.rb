# frozen_string_literal: true

require "test_helper"
require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "stringio"
require "tmpdir"
require_relative "../script/ci/acceptance_runner"
require_relative "support/ci_acceptance"

class CIAcceptanceSupportTest < Minitest::Test
  SHIM = File.expand_path("../script/ci/rewindlyd", __dir__)
  GUARD = File.expand_path("support/ci_acceptance", __dir__)
  VALID_SUMMARY = { expected_tests: 4, tests: 4, assertions: 4, failures: 0, errors: 0, skips: 0, success: true }.freeze

  def setup
    @directory = Dir.mktmpdir("rewindly-ci-support-test-")
    @output = StringIO.new
    @error = StringIO.new
  end

  def teardown
    FileUtils.remove_entry(@directory)
  end

  def test_requires_all_acceptance_opt_ins
    env = valid_environment
    env.delete("REWINDLY_RAILS_ACCEPTANCE_SPLIT")

    assert_equal 1, build_runner(env: env).run
    assert_includes @error.string, "REWINDLY_RAILS_ACCEPTANCE_SPLIT"
    assert_empty Dir.children(@directory)
  end

  def test_requires_explicit_database_url_and_executable_binary
    [
      ["REWINDLY_RAILS_ACCEPTANCE_DATABASE_URL", nil, "explicit PostgreSQL"],
      ["REWINDLY_RAILS_ACCEPTANCE_DATABASE_URL", "postgresql://test:test@127.0.0.1", "explicit PostgreSQL"],
      ["REWINDLY_RAILS_ACCEPTANCE_MYSQL_URL", nil, "explicit MySQL"],
      ["REWINDLY_RAILS_ACCEPTANCE_MYSQL_URL", "mysql://localhost/", "explicit MySQL"],
      ["REWINDLYD_BINARY", File.join(@directory, "missing"), "executable source-built"]
    ].each do |key, value, message|
      @error.truncate(0)
      @error.rewind
      env = valid_environment.merge(key => value)
      assert_equal 1, build_runner(env: env).run
      assert_includes @error.string, message
    end
  end

  def test_rejects_missing_summary_even_after_successful_child_exit
    runner = build_runner(code: 'puts "completed without reporter"')

    assert_equal 1, runner.run
    assert_includes @error.string, "strict test summary"
    assert_includes File.read(File.join(runner.run_directory, "acceptance.log")), "completed without reporter"
  end

  def test_accepts_complete_summary_and_captures_child_transcript
    runner = build_runner(code: <<~RUBY)
      require "json"
      puts "acceptance stdout"
      warn "acceptance stderr"
      File.write(File.join(ENV.fetch("REWINDLY_RAILS_ACCEPTANCE_LOG_DIR"), "summary.json"),
        JSON.generate(#{VALID_SUMMARY.inspect}))
    RUBY

    assert_equal 0, runner.run
    transcript = File.read(File.join(runner.run_directory, "acceptance.log"))
    assert_includes transcript, "acceptance stdout"
    assert_includes transcript, "acceptance stderr"
    assert_includes @output.string, runner.run_directory
  end

  def test_rejects_summary_with_skips_or_partial_execution
    [{ skips: 1 }, { tests: 3 }, { success: false }].each do |change|
      summary = VALID_SUMMARY.merge(change)
      runner = build_runner(code: <<~RUBY)
        require "json"
        File.write(File.join(ENV.fetch("REWINDLY_RAILS_ACCEPTANCE_LOG_DIR"), "summary.json"),
          JSON.generate(#{summary.inspect}))
      RUBY
      assert_equal 1, runner.run
    end
  end

  def test_daemon_shim_preserves_exec_pid_arguments_and_both_output_streams
    binary = fake_binary(<<~RUBY)
      require "json"
      puts JSON.generate(pid: Process.pid, argv: ARGV)
      warn "daemon stderr"
    RUBY
    _stdout, _stderr, status = Open3.capture3(valid_environment.merge("REWINDLYD_BINARY" => binary),
                                              RbConfig.ruby, SHIM, "--http-addr", "127.0.0.1:19000")

    assert status.success?
    record = JSON.parse(File.read(Dir[File.join(@directory, "daemon-*.json")].fetch(0)))
    log = File.read(File.join(@directory, "daemon-#{record.fetch('pid')}.log"))
    output = JSON.parse(log.lines.first)
    assert_equal record.fetch("pid"), output.fetch("pid")
    assert_equal %w[--http-addr 127.0.0.1:19000], output.fetch("argv")
    assert_includes log, "daemon stderr"
  end

  def test_child_failure_terminates_owned_orphan_daemon_and_preserves_logs
    runner = runner_with_sleeping_daemon("exit 7")

    assert_equal 7, runner.run
    assert_daemon_terminated(runner)
  end

  def test_timeout_terminates_child_and_owned_daemon
    runner = runner_with_sleeping_daemon("sleep 30", timeout: "2")

    assert_equal 124, runner.run
    assert_includes @error.string, "timed out"
    assert_daemon_terminated(runner)
  end

  def test_timeout_kills_child_that_ignores_term
    runner = build_runner(env: valid_environment.merge("REWINDLY_RAILS_ACCEPTANCE_TIMEOUT" => "1"), code: <<~RUBY)
      Signal.trap("TERM") {}
      File.write(File.join(ENV.fetch("REWINDLY_RAILS_ACCEPTANCE_LOG_DIR"), "stubborn-child.pid"), Process.pid.to_s)
      sleep 30
    RUBY

    assert_equal 124, runner.run
    pid = File.read(File.join(runner.run_directory, "stubborn-child.pid")).to_i
    assert_raises(Errno::ESRCH) { Process.kill(0, pid) }
  end

  def test_reporter_fails_skips_empty_runs_and_partial_runs
    [[4, 4, true], [4, 3, false], [0, 0, false], [4, 4, false]].each_with_index do |(expected, count, passed), index|
      reporter = RewindlyCI::AcceptanceGuard::Reporter.new(
        @output, {}, expected_tests: expected, summary_path: File.join(@directory, "summary-#{index}.json")
      )
      reporter.start
      record_results(reporter, count, skip_first: index == 3)
      reporter.report

      assert_equal passed, reporter.passed?
      summary = JSON.parse(File.read(File.join(@directory, "summary-#{index}.json")))
      assert_equal passed, summary.fetch("success")
      assert_equal count, summary.fetch("tests")
    end
  end

  def test_guard_plugin_rejects_skipped_acceptance_in_real_minitest_process
    code = <<~RUBY
      require "minitest/autorun"
      require #{GUARD.inspect}
      class SyntheticAcceptanceTest < Minitest::Test
        def test_one; assert true; end
        def test_two; assert true; end
        def test_three; assert true; end
        def test_four; skip "not configured"; end
      end
    RUBY
    output, status = Open3.capture2e(valid_environment.merge("REWINDLY_RAILS_ACCEPTANCE_STRICT" => "1"),
                                     RbConfig.ruby, "-e", code)

    refute status.success?, output
    summary = JSON.parse(File.read(File.join(@directory, "summary.json")))
    assert_equal 4, summary.fetch("expected_tests")
    assert_equal 1, summary.fetch("skips")
    refute summary.fetch("success")
  end

  private

  def record_results(reporter, count, skip_first:)
    count.times do |number|
      result = Minitest::Test.new("test_#{number}")
      result.assertions = 1
      result.failures << Minitest::Skip.new("missing opt-in") if skip_first && number.zero?
      reporter.record(Minitest::Result.from(result))
    end
  end

  def valid_environment
    ENV.to_h.merge(
      "REWINDLY_RAILS_ACCEPTANCE_POSTGRES" => "1",
      "REWINDLY_RAILS_ACCEPTANCE_PARALLEL" => "1",
      "REWINDLY_RAILS_ACCEPTANCE_SPLIT" => "1",
      "REWINDLY_RAILS_ACCEPTANCE_MYSQL_URL" => "mysql://test:test@127.0.0.1:3306/rewindly_ci_test",
      "REWINDLY_RAILS_ACCEPTANCE_DATABASE_URL" => "postgresql://test:test@127.0.0.1:5432/rewindly_ci_test",
      "REWINDLYD_BINARY" => RbConfig.ruby,
      "REWINDLY_RAILS_ACCEPTANCE_LOG_DIR" => @directory,
      "REWINDLY_RAILS_ACCEPTANCE_TIMEOUT" => "5"
    )
  end

  def build_runner(env: valid_environment, code: "exit 0")
    # Synthetic children only need the standard library; keep Bundler boot
    # overhead out of their deliberately short timeout and daemon tests.
    RewindlyCI::AcceptanceRunner.new(env: env.merge("RUBYOPT" => nil), command: [RbConfig.ruby, "-e", code],
                                     output: @output, error: @error, cleanup_timeout: 0.3)
  end

  def fake_binary(code)
    path = File.join(@directory, "fake-rewindlyd-#{Dir.children(@directory).length}")
    File.write(path, "#!#{RbConfig.ruby}\nSTDOUT.sync = true\nSTDERR.sync = true\n#{code}")
    File.chmod(0o755, path)
    path
  end

  def runner_with_sleeping_daemon(ending, timeout: "5")
    binary = fake_binary(<<~RUBY)
      Signal.trap("TERM") { puts "TERM handled"; exit }
      puts "daemon ready"
      sleep 30
    RUBY
    build_runner(env: valid_environment.merge("REWINDLYD_BINARY" => binary,
                                              "REWINDLY_RAILS_ACCEPTANCE_TIMEOUT" => timeout), code: <<~RUBY)
                                                Process.spawn(ENV.fetch("REWINDLYD_PATH"))
                                                directory = ENV.fetch("REWINDLY_RAILS_ACCEPTANCE_LOG_DIR")
                                                deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
                                                until Dir[File.join(directory, "daemon-*.log")].any? { |path| File.read(path).include?("daemon ready") }
                                                  raise "daemon did not start" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
                                                  sleep 0.01
                                                end
                                                #{ending}
                                              RUBY
  end

  def assert_daemon_terminated(runner)
    path = Dir[File.join(runner.run_directory, "daemon-*.log")].fetch(0)
    assert_includes File.read(path), "daemon ready"
    assert_includes File.read(path), "TERM handled"
    record = JSON.parse(File.read(path.sub(/\.log\z/, ".json")))
    assert_equal File.basename(path, ".log"), "daemon-#{record.fetch('pid')}"
    assert_operator record.fetch("process_group"), :>, 0
  end
end
