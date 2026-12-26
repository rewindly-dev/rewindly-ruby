# frozen_string_literal: true

require 'stringio'
require 'test_helper'

class DaemonLifecycleTest < Minitest::Test
  FakeProcess = Struct.new(:pid, :join_count, keyword_init: true) do
    def join(_timeout)
      self.join_count += 1
    end
  end

  FakeThread = Struct.new(:kill_count, keyword_init: true) do
    def kill
      self.kill_count += 1
    end
  end

  def test_start_spawns_configured_command_and_waits_until_ready
    daemon = configured_daemon
    process = FakeProcess.new(pid: 1234, join_count: 0)
    captured = nil
    popen = lambda do |environment, *command|
      captured = [environment, command]
      [StringIO.new, StringIO.new, StringIO.new, process]
    end

    start_with_captured_output(daemon, popen)

    assert_equal 1234, daemon.pid
    assert_equal({ 'REWINDLY_BENCH' => '1' }, captured[0])
    assert_equal expected_command, captured[1]
  ensure
    daemon&.instance_variable_set(:@pid, nil)
  end

  def test_start_redirects_unrequested_logs_to_null
    daemon = Rewindly::Daemon.new
    process = FakeProcess.new(pid: 1234, join_count: 0)
    spawn = lambda do |_env, *_command, **redirects|
      assert_equal({ in: File::NULL, out: File::NULL, err: File::NULL }, redirects)
      process.pid
    end

    Process.stub(:spawn, spawn) do
      Process.stub(:detach, lambda { |pid|
        assert_equal process.pid, pid
        process
      }) do
        daemon.stub(:wait_for_ready, nil) { assert_same daemon, daemon.start }
      end
    end
    assert_equal process.pid, daemon.pid
  end

  def test_start_is_idempotent_while_running
    daemon = Rewindly::Daemon.new
    daemon.stub(:running?, true) { assert_same daemon, daemon.start }
  end

  def test_start_reports_missing_binary
    daemon = Rewindly::Daemon.new(binary: '/missing/rewindlyd')

    Process.stub(:spawn, ->(*) { raise Errno::ENOENT }) do
      error = assert_raises(Rewindly::Daemon::Error) { daemon.start }
      assert_includes error.message, "rewindlyd binary not found at '/missing/rewindlyd'"
      assert_includes error.message, 'REWINDLYD_PATH'
    end
  end

  def test_stop_terminates_process_and_clears_resources
    daemon = populated_daemon
    process = daemon.instance_variable_get(:@process_thread)
    stdout_thread = daemon.instance_variable_get(:@stdout_thread)
    stderr_thread = daemon.instance_variable_get(:@stderr_thread)
    signal = nil

    Process.stub(:kill, ->(name, pid) { signal = [name, pid] }) { daemon.stop }

    assert_equal ['TERM', 4321], signal
    assert_equal 1, process.join_count
    assert_equal 1, stdout_thread.kill_count
    assert_equal 1, stderr_thread.kill_count
    assert_nil daemon.pid
    refute daemon.running?
  end

  def test_stop_kills_a_process_that_ignores_term
    daemon = populated_daemon
    process = daemon.instance_variable_get(:@process_thread)
    waits = []
    signals = []

    process.stub(:join, lambda { |timeout = nil|
      waits << timeout
      timeout ? nil : process
    }) do
      Process.stub(:kill, ->(signal, pid) { signals << [signal, pid] }) { daemon.stop }
    end

    assert_equal [['TERM', 4321], ['KILL', 4321]], signals
    assert_equal [5, nil], waits
    assert_nil daemon.pid
  end

  def test_wait_for_ready_reports_early_process_exit
    daemon = populated_daemon

    daemon.stub(:running?, false) do
      Process.stub(:kill, ->(*) { raise Errno::ESRCH }) do
        error = assert_raises(Rewindly::Daemon::Error) { daemon.send(:wait_for_ready, 1) }
        assert_equal 'Daemon exited before becoming ready', error.message
      end
    end
    assert_nil daemon.pid
  end

  def test_stop_cleans_resources_when_process_already_exited
    daemon = populated_daemon

    Process.stub(:kill, ->(*) { raise Errno::ESRCH }) { daemon.stop }

    assert_nil daemon.pid
    assert_nil daemon.instance_variable_get(:@process_thread)
  end

  def test_stop_without_pid_is_safe
    daemon = Rewindly::Daemon.new
    assert_nil daemon.stop
  end

  def test_stop_without_process_thread_is_safe
    daemon = populated_daemon
    daemon.instance_variable_set(:@process_thread, nil)

    Process.stub(:kill, nil) { daemon.stop }

    assert_nil daemon.pid
  end

  def test_running_checks_process_and_handles_missing_process
    daemon = Rewindly::Daemon.new
    daemon.instance_variable_set(:@pid, 123)

    Process.stub(:kill, ->(signal, pid) { assert_equal [0, 123], [signal, pid] }) do
      assert daemon.running?
    end
    Process.stub(:kill, ->(*) { raise Errno::ESRCH }) { refute daemon.running? }
  end

  def test_control_plane_url
    daemon = Rewindly::Daemon.new(http_addr: 'localhost:14000')
    assert_equal 'http://localhost:14000', daemon.control_plane_url
  end

  private

  def start_with_captured_output(daemon, popen)
    Open3.stub(:popen3, popen) do
      daemon.stub(:start_drain_thread, FakeThread.new(kill_count: 0)) do
        daemon.stub(:wait_for_ready, nil) { assert_same daemon, daemon.start(wait_timeout: 3) }
      end
    end
  end

  def configured_daemon
    Rewindly::Daemon.new(
      binary: '/bin/rewindlyd', http_addr: '127.0.0.1:14000', log_level: :debug,
      db_type: :postgres, env: { 'REWINDLY_BENCH' => '1' }, log_output: StringIO.new
    )
  end

  def expected_command
    [
      '/bin/rewindlyd', '--http-addr', '127.0.0.1:14000',
      '--log-level', 'debug', '--db-type', 'postgres'
    ]
  end

  def populated_daemon
    daemon = Rewindly::Daemon.new
    daemon.instance_variable_set(:@pid, 4321)
    daemon.instance_variable_set(:@stdin, StringIO.new)
    daemon.instance_variable_set(:@stdout, StringIO.new)
    daemon.instance_variable_set(:@stderr, StringIO.new)
    daemon.instance_variable_set(:@process_thread, FakeProcess.new(pid: 4321, join_count: 0))
    daemon.instance_variable_set(:@stdout_thread, FakeThread.new(kill_count: 0))
    daemon.instance_variable_set(:@stderr_thread, FakeThread.new(kill_count: 0))
    daemon
  end
end

class DaemonReadinessTest < Minitest::Test
  def test_drain_thread_forwards_prefixed_output
    output = StringIO.new
    daemon = Rewindly::Daemon.new(log_output: output)
    thread = daemon.send(:start_drain_thread, StringIO.new("first\nsecond\n"))
    thread.join

    assert_equal "[rewindlyd] first\n[rewindlyd] second\n", output.string
  end

  def test_drain_thread_ignores_closed_io
    io = Object.new
    io.define_singleton_method(:each_line) { raise IOError, 'closed' }
    daemon = Rewindly::Daemon.new
    daemon.send(:start_drain_thread, io).join
  end

  def test_drain_thread_discards_output_without_log_target
    daemon = Rewindly::Daemon.new
    daemon.send(:start_drain_thread, StringIO.new("discarded\n")).join
  end

  def test_wait_for_ready_retries_connection_refusal
    daemon = Rewindly::Daemon.new
    attempts = 0
    getter = lambda do |_uri|
      attempts += 1
      raise Errno::ECONNREFUSED if attempts == 1

      Net::HTTPOK.new('1.1', '200', 'OK')
    end

    Net::HTTP.stub(:get_response, getter) do
      daemon.stub(:sleep, nil) { daemon.send(:wait_for_ready, 1) }
    end

    assert_equal 2, attempts
  end

  def test_wait_for_ready_retries_unsuccessful_response
    daemon = Rewindly::Daemon.new
    responses = [Net::HTTPServiceUnavailable.new('1.1', '503', 'Unavailable'), Net::HTTPOK.new('1.1', '200', 'OK')]

    Net::HTTP.stub(:get_response, ->(_uri) { responses.shift }) do
      daemon.stub(:sleep, nil) { daemon.send(:wait_for_ready, 1) }
    end

    assert_empty responses
  end

  def test_wait_for_ready_times_out_and_stops_daemon
    daemon = Rewindly::Daemon.new
    stopped = false

    Timeout.stub(:timeout, ->(*) { raise Timeout::Error }) do
      daemon.stub(:stop, -> { stopped = true }) do
        error = assert_raises(Rewindly::Daemon::Error) { daemon.send(:wait_for_ready, 1) }
        assert_equal 'Daemon failed to start within 1 seconds', error.message
      end
    end

    assert stopped
  end
end
