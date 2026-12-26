# frozen_string_literal: true

require 'test_helper'

module SessionTestSupport
  FakeHTTP = Struct.new(
    :responses,
    :requests,
    :use_ssl,
    :open_timeout,
    :read_timeout,
    :write_timeout,
    :keep_alive_timeout,
    :running,
    :finish_count,
    keyword_init: true
  ) do
    def start
      self.running = true
      self
    end

    def started?
      running
    end

    def request(request)
      requests << request
      responses.shift || SessionTestSupport.response(Net::HTTPOK, '200', '{}')
    end

    def finish
      self.finish_count += 1
      self.running = false
    end
  end

  def self.response(type, code, body = '')
    response = type.new('1.1', code, type.name)
    response.instance_variable_set(:@body, body)
    response.instance_variable_set(:@read, true)
    response
  end

  private

  def response(type, code, body = '')
    SessionTestSupport.response(type, code, body)
  end

  def fake_http(*responses)
    FakeHTTP.new(responses: responses, requests: [], running: false, finish_count: 0)
  end

  def tcp_session
    Rewindly::Session.new(
      db_type: :postgres,
      control_plane: 'http://127.0.0.1:13000',
      upstream: 'db.internal:5432',
      database: 'mydb',
      user: 'postgres',
      password: 'secret',
      worker_id: 2,
      base_port: 15_432,
      search_path: 'core,public',
      except_tables: { 'currencies' => { cached: true } },
      passthrough: true
    )
  end
end

class SessionHTTPTest < Minitest::Test
  include SessionTestSupport

  def test_failed_post_discards_the_connection_before_close
    session = tcp_session
    first = fake_http(response(Net::HTTPOK, '200'))
    replacement = fake_http(response(Net::HTTPNoContent, '204'))
    http_clients = [first, replacement]

    Net::HTTP.stub(:new, ->(*) { http_clients.shift }) do
      session.create
      assert_stale_connection_failure(first, session)
      assert_equal 1, first.finish_count

      session.close
    end

    assert_equal %w[POST POST], first.requests.map(&:method)
    assert_equal ['DELETE'], replacement.requests.map(&:method)
    assert_empty http_clients
  end

  def test_persistent_http_reconnects_for_a_different_origin_or_process
    connections = Array.new(3) { fake_http }
    first, second, third = connections
    session = tcp_session

    Net::HTTP.stub(:new, ->(_host, _port) { connections.shift }) do
      assert_same first, session.send(:persistent_http, URI('http://127.0.0.1:13000'))
      assert_same second, session.send(:persistent_http, URI('https://localhost:13001'))
      session.instance_variable_set(:@http_pid, -1)
      assert_same third, session.send(:persistent_http, URI('https://localhost:13001'))
    end

    assert_equal 1, first.finish_count
    assert_equal 1, second.finish_count
    assert third.use_ssl
    assert_equal Rewindly::Session::HTTP_TIMEOUT, third.open_timeout
  ensure
    session&.send(:close_http)
  end

  def test_close_http_tolerates_already_closed_peer
    http = fake_http
    http.define_singleton_method(:finish) { raise IOError, 'closed' }
    session = tcp_session
    session.instance_variable_set(:@http, http)
    http.start

    session.send(:close_http)

    assert_nil session.instance_variable_get(:@http)
  end

  def test_normalizers_handle_unknown_values
    session = tcp_session

    unknown_tables = Object.new
    unknown_tables.define_singleton_method(:empty?) { false }
    assert_raises(ArgumentError) { session.send(:normalize_except_tables, unknown_tables) }
    assert_equal({ feature_flags: { cached: false } }, session.send(:normalize_except_tables, feature_flags: true))
    assert_raises(ArgumentError) { session.send(:normalize_passthrough, :unknown) }
    assert_raises(ArgumentError) { session.send(:normalize_passthrough, 'disabled') }
    assert_raises(ArgumentError) { session.send(:normalize_passthrough, 'enabled') }
  end

  def test_internal_nil_guards_are_safe
    session = tcp_session
    session.config[:except_tables] = nil

    Net::HTTP.stub(:new, fake_http(response(Net::HTTPOK, '200'))) { session.create }

    assert_nil Rewindly::Session.allocate.send(:close_http)
    refute session.send(:finish_http)
    assert_nil session.send(:finish_http)
  end

  private

  def assert_stale_connection_failure(first, session)
    first.stub(:request, lambda { |request|
      first.requests << request
      raise EOFError, 'stale socket'
    }) do
      assert_raises(EOFError) { session.start_test('example') }
    end
  end
end

class SessionLifecycleTest < Minitest::Test
  include SessionTestSupport

  def test_setup_requires_acknowledgement_for_new_exceptions
    accepted = response(Net::HTTPNoContent, '204')
    accepted['rewindly-setup-except-tables'] = '1'
    http = fake_http(response(Net::HTTPOK, '200'), accepted, response(Net::HTTPNoContent, '204'))
    Net::HTTP.stub(:new, http) do
      session = tcp_session.create
      tables = { 'accounts' => { cached: true } }
      session.setup_completed(except_tables: tables)
      assert_equal({ except_tables: tables }.to_json, http.requests.last.body)
      assert_raises(Rewindly::SessionError) { session.setup_completed(except_tables: tables) }
    end
  end

  def test_tcp_session_lifecycle_sends_expected_requests
    http = tcp_lifecycle_http
    session = tcp_session

    Net::HTTP.stub(:new, http) do
      assert_same session, session.create
      session.setup_completed
      session.start_test('User test */ with spaces!')
      session.end_test
      assert_equal(
        { state: 'connected', tables: ['users'], restore_tables: ['profiles'] },
        session.status
      )
      session.close
    end

    assert_lifecycle_requests(http)
  end

  def test_lifecycle_errors_include_json_or_http_status
    cases = [
      [:create, response(Net::HTTPBadRequest, '400', '{"error":"invalid session"}'),
       'Failed to create session: invalid session'],
      [:setup_completed, response(Net::HTTPInternalServerError, '500', 'not json'), 'Setup failed: HTTP 500'],
      [:start_test, response(Net::HTTPConflict, '409', '{"error":"already testing"}'),
       'Failed to start test: already testing'],
      [:end_test, response(Net::HTTPInternalServerError, '500', '{"error":"cleanup failed"}'),
       'Cleanup failed: cleanup failed'],
      [:status, response(Net::HTTPNotFound, '404', ''), 'Failed to get session status: HTTP 404'],
      [:close, response(Net::HTTPInternalServerError, '500', '{}'), 'Failed to close session: HTTP 500']
    ]

    cases.each do |method, result, message|
      session = tcp_session
      arguments = method == :start_test ? ['example'] : []
      Net::HTTP.stub(:new, fake_http(result)) do
        error = assert_raises(Rewindly::SessionError) { session.public_send(method, *arguments) }
        assert_equal message, error.message
      end
    ensure
      session&.send(:close_http)
    end
  end

  def test_end_test_returns_metadata_in_one_request
    session = tcp_session
    result = response(Net::HTTPOK, '200', '{"restore_tables":["profiles"],"restore_all_dependents":false}')
    http = fake_http(result)

    Net::HTTP.stub(:new, http) do
      assert_equal(
        { restore_tables: ['profiles'], restore_all_dependents: false },
        session.end_test
      )
      assert_equal ['POST'], http.requests.map(&:method)
      assert_equal ["/sessions/#{session.proxy_port}/test/end"], http.requests.map(&:path)
    end
  ensure
    session&.send(:close_http)
  end

  def test_end_test_raises_for_cleanup_failure
    session = tcp_session
    result = response(Net::HTTPInternalServerError, '500', '{"error":"cleanup failed"}')

    Net::HTTP.stub(:new, fake_http(result)) do
      error = assert_raises(Rewindly::SessionError) { session.end_test }
      assert_equal 'Cleanup failed: cleanup failed', error.message
    end
  ensure
    session&.send(:close_http)
  end

  def test_start_test_error_exposes_http_status
    session = tcp_session
    result = response(Net::HTTPPreconditionFailed, '412', '{"error":"not connected"}')

    Net::HTTP.stub(:new, fake_http(result)) do
      error = assert_raises(Rewindly::SessionError) { session.start_test('example') }
      assert_equal 412, error.status
    end
  ensure
    session&.send(:close_http)
  end

  def test_with_test_returns_value_and_always_ends_started_test
    session = tcp_session
    calls = []

    session.stub(:start_test, ->(name) { calls << [:start, name] }) do
      session.stub(:end_test, -> { calls << [:end] }) do
        assert_equal :result, session.with_test('example') { :result }
        assert_raises(RuntimeError) { session.with_test('failure') { raise 'boom' } }
      end
    end

    assert_equal [[:start, 'example'], [:end], [:start, 'failure'], [:end]], calls
  end

  def test_with_test_does_not_end_when_start_fails
    session = tcp_session
    ended = false

    session.stub(:start_test, ->(_name) { raise Rewindly::SessionError, 'failed' }) do
      session.stub(:end_test, -> { ended = true }) do
        assert_raises(Rewindly::SessionError) { session.with_test('example') { flunk } }
      end
    end

    refute ended
  end

  private

  def tcp_lifecycle_http
    fake_http(
      response(Net::HTTPOK, '200'),
      response(Net::HTTPNoContent, '204'),
      response(Net::HTTPOK, '200'),
      response(Net::HTTPOK, '200', '{"restore_tables":[],"restore_all_dependents":false}'),
      response(
        Net::HTTPOK,
        '200',
        '{"state":"connected","tables":["users"],"restore_tables":["profiles"]}'
      ),
      response(Net::HTTPNoContent, '204')
    )
  end

  def assert_lifecycle_requests(http)
    assert_equal %w[POST POST POST POST GET DELETE], http.requests.map(&:method)
    assert_equal lifecycle_tcp_paths, http.requests.map(&:path)
    assert_equal expected_tcp_create_body, JSON.parse(http.requests[0].body, symbolize_names: true)
    assert_equal({ name: 'User_test_with_spaces' }, JSON.parse(http.requests[2].body, symbolize_names: true))
    assert_equal 1, http.finish_count
  end

  def lifecycle_tcp_paths
    ['/sessions', '/sessions/15434/setup', '/sessions/15434/test', '/sessions/15434/test/end', '/sessions/15434',
     '/sessions/15434']
  end

  def expected_tcp_create_body
    {
      upstream: 'db.internal:5432', database: 'mydb', user: 'postgres', password: 'secret',
      port: 15_434, search_path: 'core,public', passthrough: true,
      except_tables: { currencies: { cached: true } }
    }
  end
end
