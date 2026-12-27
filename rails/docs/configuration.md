# Rails configuration

## Configuration Options

In `config/initializers/rewindly.rb`, guard test-only settings so other environments can boot without the gem. Choose the overrides you need.

```ruby
return unless Rails.env.test?

Rewindly::Rails.configure do |config|
  # Logging
  config.log_level = :warn         # :debug, :info, :warn, :error (strings also accepted)
  config.log_output = $stderr      # Set to see daemon logs

  # Connection (auto-detected from database.yml)
  config.upstream = "127.0.0.1:5432"
  config.database = "myapp_test"
  config.user = "postgres"
  config.password = ""

  # Ports
  config.base_port = 15432         # Default: 15432 (PostgreSQL), 13306 (MySQL)
  config.http_addr = "127.0.0.1:13000"

  # PostgreSQL schema search path
  config.search_path = "core,public"

  # Tables to exclude or cache
  config.except_tables = {}

  # Reuse Rails fixtures in Minitest and rspec-rails (default: false)
  config.preload_fixtures = true
end
```

## Reusing a daemon

Use a separate `http_addr` for each database engine. Before opening a session,
Rails checks the `rewindly-db-type` header on `/healthz` and raises
`Rewindly::Rails::ConfigurationError` if the engine differs.

## PostgreSQL with Custom Schema

If your Rails application uses a custom schema:

```yaml
# config/database.yml
test:
  adapter: postgresql
  database: myapp_test
  schema_search_path: "core,public"  # Auto-detected by Rewindly
```

## Manual Control

The framework hooks normally manage the lifecycle. These calls show the individual operations.

```ruby
# Start manually
Rewindly::Rails.start

# Setup with seed data
Rewindly::Rails.setup do
  SeedFu.seed!
end

# Access session info
Rewindly::Rails.session          # => Rewindly::Session
Rewindly::Rails.proxy_port       # => 15432

# Test lifecycle (usually called automatically)
Rewindly::Rails.start_test("test_user_creation")
Rewindly::Rails.end_test
Rewindly::Rails.stop
```

## How It Works

1. **Before Suite**: Starts `rewindlyd` daemon
2. **Setup**: Creates session, reconnects ActiveRecord through proxy, optionally caches PKs
3. **Around Each Test**: Calls `start_test` / `end_test` to track and cleanup tables
4. **After Suite**: Closes session and stops daemon

The proxy tracks modifications only on connections routed through it. At the end of each test, it cleans up modified tables (using PK cache if configured).
