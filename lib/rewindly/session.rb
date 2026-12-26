# frozen_string_literal: true

require 'net/http'
require 'json'
require 'uri'

module Rewindly
  # Error raised when session operations fail.
  class SessionError < Error
    attr_reader :status

    def initialize(message, status: nil)
      super(message)
      @status = status
    end
  end

  module SessionHTTP
    private

    def endpoint_uri(suffix)
      control_plane = config[:control_plane]
      port = proxy_port
      # Publish a complete snapshot so readers never mix ports or origins.
      endpoints = @endpoints
      return endpoints.fetch(suffix) if endpoints && endpoints[:origin] == control_plane && endpoints[:port] == port

      endpoints = build_endpoints(control_plane, port)
      @endpoints = endpoints.freeze
      endpoints.fetch(suffix)
    end

    def build_endpoints(control_plane, port)
      base = "#{control_plane}/sessions"
      endpoints = { origin: control_plane.dup.freeze, port: port, nil => URI.parse(base) }
      ['', '/setup', '/test', '/test/end'].each do |path|
        endpoints[path] = URI.parse("#{base}/#{port}#{path}")
      end
      endpoints
    end

    def http_post(uri, body = nil)
      request = Net::HTTP::Post.new(uri)
      if body
        request['Content-Type'] = 'application/json'
        request.body = JSON.generate(body)
      end

      http_request(uri, request)
    end

    def http_get(uri)
      request = Net::HTTP::Get.new(uri)
      http_request(uri, request)
    end

    def http_delete(uri)
      request = Net::HTTP::Delete.new(uri)
      http_request(uri, request)
    end

    def http_request(uri, request)
      @http_mutex.synchronize do
        persistent_http(uri).request(request)
      rescue StandardError
        # A failed request may have reached the server. Discard the connection
        # so the next operation starts fresh, and let the caller see the error.
        finish_http
        raise
      end
    end

    def persistent_http(uri)
      # A Net::HTTP socket cannot be shared across a fork or reused for a
      # different origin. Sessions are normally created after Rails forks, but
      # resetting here also keeps direct Session usage safe.
      if @http && (@http_pid != Process.pid || @http_origin.scheme != uri.scheme ||
                   @http_origin.host != uri.host || @http_origin.port != uri.port)
        finish_http
      end

      return @http if @http&.started?

      http = build_http(uri)
      http.start
      @http = http
      @http_origin = uri
      @http_pid = Process.pid
      http
    end

    def close_http
      return unless @http_mutex

      @http_mutex.synchronize { finish_http }
    end

    def finish_http
      @http&.finish if @http&.started?
    rescue IOError, SystemCallError
      # The peer may already have closed an idle keep-alive connection.
    ensure
      @http = nil
      @http_origin = nil
      @http_pid = nil
    end

    def build_http(uri)
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.scheme == 'https'
      http.open_timeout = Session::HTTP_TIMEOUT
      http.read_timeout = Session::HTTP_TIMEOUT
      http.write_timeout = Session::HTTP_TIMEOUT
      http.keep_alive_timeout = Session::HTTP_KEEP_ALIVE_TIMEOUT
      http
    end
  end
  private_constant :SessionHTTP

  module SessionOptions
    private

    def create_session_body
      options = config
      body = {
        port: proxy_port,
        upstream: options[:upstream],
        database: options[:database],
        user: options[:user],
        password: options[:password]
      }

      # Add search_path for PostgreSQL if configured
      body[:search_path] = options[:search_path] if options[:search_path]

      # Bypass SQL tracking while retaining the proxy transport.
      body[:passthrough] = options[:passthrough]

      # Add except_tables if configured (tables excluded from cleanup)
      # Format: { "table_name" => { "cached" => true/false } }
      tables = options[:except_tables]
      body[:except_tables] = normalize_except_tables(tables) if tables&.any?

      body
    end

    def apply_defaults(config)
      db_type = config[:db_type]

      {
        db_type: db_type,
        control_plane: config[:control_plane] || 'http://127.0.0.1:13000',
        upstream: config[:upstream] || "127.0.0.1:#{DBType.default_port(db_type)}",
        database: config[:database],
        user: config[:user] || '',
        password: config[:password] || '',
        worker_id: config[:worker_id] || 0,
        base_port: config[:base_port] || DBType.default_proxy_port(db_type),
        search_path: config[:search_path],
        except_tables: config[:except_tables] || {},
        passthrough: normalize_passthrough(config[:passthrough])
      }
    end

    # Normalize except_tables to the API format
    # @param tables [Hash] Tables configuration
    # @return [Hash] Normalized format { "table" => { "cached" => bool } }
    def normalize_except_tables(tables)
      return {} if tables.nil? || tables.empty?

      raise ArgumentError, 'except_tables must be a Hash' unless tables.is_a?(Hash)

      # Hash format: normalize values
      tables.transform_values do |v|
        if v.is_a?(Hash)
          { cached: v[:cached] || v['cached'] || false }
        else
          { cached: false }
        end
      end
    end

    # Validate passthrough mode as a boolean.
    # @param value [Boolean, nil] Whether SQL tracking is bypassed
    # @return [Boolean]
    def normalize_passthrough(value)
      case value
      when nil, false
        false
      when true
        true
      else
        raise ArgumentError, 'passthrough must be true or false'
      end
    end
  end
  private_constant :SessionOptions

  # Manages a session with the Rewindly control plane.
  # This is the preferred way to use Rewindly.
  class Session
    include SessionOptions
    include SessionHTTP

    attr_reader :config

    SETUP_EXCEPT_TABLES_HEADER = 'rewindly-setup-except-tables'

    # Cleanup operations may take time for large tables or complex constraints.
    HTTP_TIMEOUT = 120
    HTTP_KEEP_ALIVE_TIMEOUT = 120

    # @param config [Hash] Configuration options
    # @option config [Symbol] :db_type Database type (:mysql, :postgres or :sqlite)
    # @option config [String] :control_plane Control plane HTTP address
    # @option config [String] :upstream Upstream database address
    # @option config [String] :database Database name
    # @option config [String] :user Database user
    # @option config [String] :password Database password
    # @option config [Integer] :worker_id Worker ID for port calculation
    # @option config [Integer] :base_port Base port (proxy port = base_port + worker_id)
    # @option config [String] :search_path PostgreSQL search_path for cleanup queries (e.g., "core,public")
    # @option config [Array<String>] :except_tables Tables to exclude from cleanup (e.g., master data tables)
    # @option config [#call] :disconnect SQLite: stop database users and close all application connections
    # @option config [#call] :reconnect SQLite: reopen application connections after successful snapshot/restore
    def initialize(config = {})
      raise ArgumentError, 'db_type is required' unless config[:db_type]
      raise ArgumentError, 'database is required' unless config[:database]

      @config = apply_defaults(config)
      @http = nil
      @http_origin = nil
      @http_pid = nil
      @http_mutex = Mutex.new
    end

    # Creates a new session with the control plane.
    # This spawns a proxy on the configured port.
    # @return [self]
    # @raise [SessionError] if session creation fails
    def create
      body = create_session_body
      uri = endpoint_uri(nil)
      response = http_post(uri, body)

      unless response.is_a?(Net::HTTPSuccess)
        error = parse_error(response)
        raise SessionError, "Failed to create session: #{error}"
      end

      self
    end

    # Notifies the control plane that setup is complete.
    # This builds the PK cache for tables with cached: true.
    # Must be called after seed data is loaded and before tests start.
    # @return [void]
    # @param except_tables [Hash, nil] Additional or updated table policies for this session.
    # @raise [SessionError] if setup fails
    def setup_completed(except_tables: nil)
      uri = endpoint_uri('/setup')
      body = { except_tables: normalize_except_tables(except_tables) } if except_tables
      response = body ? http_post(uri, body) : http_post(uri)

      if response.is_a?(Net::HTTPSuccess)
        if body && response[SETUP_EXCEPT_TABLES_HEADER] != '1'
          raise SessionError, 'Daemon did not acknowledge setup except_tables'
        end

        return
      end

      error = parse_error(response)
      raise SessionError, "Setup failed: #{error}"
    end

    # Starts tracking for a new test.
    # @param test_name [String] Name of the test
    # @return [void]
    # @raise [SessionError] if start fails
    def start_test(test_name)
      sanitized = sanitize_test_name(test_name)
      uri = endpoint_uri('/test')
      body = { name: sanitized }

      response = http_post(uri, body)

      return if response.is_a?(Net::HTTPSuccess)

      error = parse_error(response)
      raise SessionError.new("Failed to start test: #{error}", status: response.code.to_i)
    end

    # Ends the current test, performs cleanup, and returns restoration metadata
    # captured before the daemon clears the tracked session state.
    # @return [Hash]
    # @raise [SessionError] if cleanup fails
    def end_test
      uri = endpoint_uri('/test/end')
      response = http_post(uri)

      if response.is_a?(Net::HTTPSuccess)
        if response.body == '{"restore_tables":[],"restore_all_dependents":false}'
          return { restore_tables: [], restore_all_dependents: false }
        end

        return JSON.parse(response.body, symbolize_names: true)
      end

      error = parse_error(response)
      raise SessionError, "Cleanup failed: #{error}"
    end

    # Gets the current session status.
    # @return [Hash] Session state with :port, :state, :test, :tables, and
    #   :restore_tables, and :restore_all_dependents keys
    # @raise [SessionError] if status check fails
    def status
      uri = endpoint_uri('')
      response = http_get(uri)

      unless response.is_a?(Net::HTTPSuccess)
        error = parse_error(response)
        raise SessionError, "Failed to get session status: #{error}"
      end

      JSON.parse(response.body, symbolize_names: true)
    end

    # Closes the session and stops the proxy.
    # @return [void]
    # @raise [SessionError] if close fails
    def close
      uri = endpoint_uri('')
      response = http_delete(uri)

      return if response.is_a?(Net::HTTPSuccess) || response.is_a?(Net::HTTPNoContent)

      error = parse_error(response)
      raise SessionError, "Failed to close session: #{error}"
    ensure
      close_http
    end

    # Returns the database type.
    # @return [Symbol]
    def db_type
      config[:db_type]
    end

    # Returns the port the proxy is listening on.
    # @return [Integer]
    def proxy_port
      config[:base_port] + config[:worker_id]
    end

    # Returns the address the proxy is listening on.
    # @return [String]
    def proxy_addr
      "127.0.0.1:#{proxy_port}"
    end

    # Returns connection options for ActiveRecord or other database clients.
    # @param user [String] Database user (optional, uses config default)
    # @param password [String] Database password (optional, uses config default)
    # @return [Hash]
    def connection_options(user: nil, password: nil)
      {
        host: '127.0.0.1',
        port: proxy_port,
        database: config[:database],
        username: user || config[:user],
        password: password || config[:password]
      }
    end

    # Returns a database connection URL.
    # @param user [String] Database user (optional, uses config default)
    # @param password [String] Database password (optional, uses config default)
    # @return [String]
    def url(user: nil, password: nil)
      scheme = config[:db_type] == DBType::POSTGRESQL ? 'postgresql' : 'mysql2'
      username = url_component(user || config[:user])
      secret = url_component(password || config[:password])
      "#{scheme}://#{username}:#{secret}@127.0.0.1:#{proxy_port}/#{url_component(config[:database])}"
    end

    # Wraps a block with start_test/end_test calls.
    # @param test_name [String] Name of the test
    # @yield The test code to run
    # @return [Object] The result of the block
    def with_test(test_name)
      started = false
      start_test(test_name)
      started = true
      yield
    ensure
      end_test if started
    end

    private

    def url_component(value)
      URI.encode_www_form_component(value).gsub('+', '%20')
    end

    def sanitize_test_name(name)
      name = name.to_s
      return name if /\A[a-zA-Z0-9_.-]*\z/.match?(name)

      name.gsub('*/', '')
          .gsub(/\s+/, '_')
          .gsub(/[^\w\-.]/, '')
    end

    def parse_error(response)
      data = JSON.parse(response.body, symbolize_names: true)
      data[:error] || "HTTP #{response.code}"
    rescue JSON::ParserError
      "HTTP #{response.code}"
    end
  end
end
