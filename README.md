# rewindly-ruby

Ruby client library for [Rewindly](https://github.com/rewindly-dev/rewindly-core), the database proxy for clean-state testing.

## Installation

Add to your Gemfile:

```ruby
gem "rewindly"
```

Or install directly:

```bash
gem install rewindly
```

## Usage

### With Rails

For Rails applications using MySQL or PostgreSQL, use the [rewindly-rails](rails/) gem which handles all the setup automatically.
SQLite currently uses explicit session hooks as described below; automatic
SQLite configuration in `rewindly-rails` is not included.

The Rails integration lives in [`rails/`](rails/) and ships as a separate
gem. From the repository root, run the Ruby client tests with
`bundle exec rake test`. To run the Rails suite, use
`cd rails && bundle install && bundle exec rake test`.

### With SQLite

Use a SQLite-capable `rewindlyd` build and `db_type: :sqlite`. Applications access
the SQLite file directly. Rewindly snapshots the entire database after fixture
loading and restores it between tests, including committed changes to existing
rows. It does not wrap tests in an outer transaction.

```ruby
require "rewindly"
require "sqlite3" # Add your application's SQLite driver to its Gemfile.
require "tmpdir"

Dir.mktmpdir("rewindly-example") do |directory|
  path = File.join(directory, "test.sqlite3")
  db = SQLite3::Database.new(path)
  db.execute_batch(<<~SQL)
    CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT);
    INSERT INTO users VALUES (1, 'baseline');
  SQL

  daemon = Rewindly::Daemon.new(db_type: :sqlite).start
  session = Rewindly::Session.new(
    db_type: :sqlite,
    database: path,
    control_plane: daemon.control_plane_url,
    disconnect: -> { db&.close; db = nil },
    reconnect: -> { db = SQLite3::Database.new(path) }
  ).create

  begin
    session.setup_completed # Disconnect, snapshot baseline, reconnect.
    session.with_test("committed update") do
      db.execute_batch("BEGIN; UPDATE users SET name = 'changed'; COMMIT;")
    end
    # The end hook restored the baseline and reopened db.
    raise "state leaked" unless db.get_first_value("SELECT name FROM users") == "baseline"
  ensure
    begin
      session.close # Disconnects; restores an active test before closing.
    ensure
      daemon.stop
    end
  end
end
```

`disconnect:` and `reconnect:` are mandatory callables. The disconnect hook must
wait for background work and stop **all** database users, including other
processes, before closing application connections. It must be safe to call
again when already disconnected. Reconnect must rebuild the application's
connections and reapply PRAGMAs. Hooks run before/after setup and end; close runs
only disconnect. On failed snapshot/restore, connections remain closed so the
operation can be retried safely. A failed end keeps the daemon test active.

For a single ActiveRecord pool, the hooks can call
`ActiveRecord::Base.connection_pool.disconnect!` and
`ActiveRecord::Base.establish_connection(adapter: "sqlite3", database: path)`.
If the application uses additional pools or processes, the hooks must handle
all of them. Disable transactional fixtures when using snapshot isolation and
keep fixture loading outside per-test hooks so setup captures the intended baseline.

- `database:` accepts a file path, expanded to an absolute path. The file must
  exist before `create`, on the same filesystem visible to the daemon.
- `connection_options` returns `{ adapter: "sqlite3", database: absolute_path }`.
- `session_id` is `base_port + worker_id` (default base: 16300). The API retains
  the name `port`, but no socket is bound; `proxy_addr` is unavailable.
- Each parallel worker must initialize its own DB file and use a distinct
  `worker_id`. Changing the worker ID does not change the filename automatically.
- Setup succeeds once per session. Whole-database restoration includes every
  table and schema object in `main`; it does not support `except_tables`,
  passthrough, `:memory:`, SQLite URIs, ATTACHed files or TEMP objects.
- After successful end, `restore_tables` is empty: no Ruby row restoration is
  needed. Status table lists are empty and connection counts are unobserved (0).

To run the Ruby integration tests against a local core build:

```sh
# In the core repository: cargo build
REWINDLY_TEST_SQLITE=1 REWINDLYD_PATH=/absolute/path/to/core/target/debug/rewindlyd \
  bundle exec rake test
```

### With Plain Ruby

```ruby
require "rewindly"
require "mysql2"

# Start the daemon
daemon = Rewindly::Daemon.new(
  db_type: "mysql",
  log_level: "warn"
).start

# Create a session
session = Rewindly::Session.new(
  db_type: :mysql,
  control_plane: daemon.control_plane_url,
  upstream: "127.0.0.1:3306",
  database: "myapp_test",
  user: "root",
  password: "secret"
).create

# Connect through the proxy
client = Mysql2::Client.new(
  host: "127.0.0.1",
  port: session.proxy_port,
  username: "root",
  password: "secret",
  database: "myapp_test"
)

# Run test with automatic cleanup
session.with_test("my_test") do
  client.query("INSERT INTO users (name) VALUES ('Alice')")
  # ... test assertions ...
end
# Data is automatically cleaned up

# Cleanup
session.close
daemon.stop
```

### Parallel Testing

For parallel test execution, use `worker_id` to assign each worker a unique proxy port:

```ruby
worker_id = ENV.fetch("TEST_ENV_NUMBER", "0").to_i

session = Rewindly::Session.new(
  db_type: :mysql,
  control_plane: daemon.control_plane_url,
  database: "myapp_test",
  user: "root",
  password: "secret",
  worker_id: worker_id  # Worker 0 -> port 13306, Worker 1 -> port 13307, etc.
).create
```

## Configuration

### Session Options

| Option | Default | Description |
|--------|---------|-------------|
| `:db_type` | **(required)** | Database type (`:mysql` or `:postgres`) |
| `:database` | **(required)** | Database name |
| `:user` | `""` | Database user |
| `:password` | `""` | Database password |
| `:control_plane` | `"http://127.0.0.1:13000"` | Control plane HTTP address |
| `:upstream` | `"127.0.0.1:3306"` (MySQL) / `"127.0.0.1:5432"` (PostgreSQL) | Upstream database address |
| `:worker_id` | `0` | Worker ID for port calculation |
| `:base_port` | `13306` (MySQL) / `15432` (PostgreSQL) | Base port (proxy port = base_port + worker_id) |
| `:search_path` | `nil` | PostgreSQL only: search_path for cleanup queries (e.g., `"core,public"`) |
| `:except_tables` | `{}` | Tables to exclude or cache (see below) |

### except_tables Configuration

```ruby
session = Rewindly::Session.new(
  db_type: :postgres,
  database: "myapp_test",
  except_tables: {
    # Use PK caching (preserve seed data, delete only test-created rows)
    "countries" => { cached: true },
    "currencies" => { cached: true },

    # Completely exclude from cleanup (tables modified during tests that
    # should never be cleaned up)
    # "audit_logs" => {},
  }
).create

# After seed data is loaded, call setup_completed to cache PKs
session.setup_completed
```

Note: Only tables actually modified during tests (INSERT/UPDATE/DELETE) are tracked and cleaned up. Tables like `schema_migrations` don't need to be listed.

### Daemon Options

| Option | Default | Description |
|--------|---------|-------------|
| `:binary` | `nil` | Path to rewindlyd binary (uses `REWINDLYD_PATH` env or `"rewindlyd"`) |
| `:http_addr` | `"127.0.0.1:13000"` | HTTP API address |
| `:log_level` | `"info"` | Log level (:trace, :debug, :info, :warn, :error) |
| `:db_type` | `"mysql"` | Database type (:mysql or :postgres) |

## Database Types

```ruby
# MySQL
session = Rewindly::Session.new(db_type: :mysql, database: "myapp_test", user: "root", password: "secret").create

# PostgreSQL
session = Rewindly::Session.new(db_type: :postgres, database: "myapp_test", user: "postgres", password: "secret").create
```

## API

### Rewindly::Session

```ruby
session = Rewindly::Session.new(config)
session.create            # Create session with control plane
session.setup_completed   # Signal setup complete (caches PKs for except_tables with cached: true)
session.start_test(name)  # Start tracking for a test
session.end_test          # End cleanup and return restoration metadata
session.status            # Get session status
session.close             # Close session and stop proxy
session.with_test(name) { ... }  # Block form of start_test/end_test

session.db_type           # Get the database type
session.proxy_port        # Get the proxy port
session.proxy_addr        # Get the proxy address
session.connection_options # Get connection options hash
session.url               # Get database connection URL
```

### Rewindly::Daemon

```ruby
daemon = Rewindly::Daemon.new(config)
daemon.start              # Start the daemon process
daemon.stop               # Stop the daemon process
daemon.running?           # Check if running
daemon.control_plane_url  # Get HTTP API URL
```

## Requirements

- Ruby 3.1+
- `rewindlyd` binary (from [rewindly-core](https://github.com/rewindly-dev/rewindly-core))

## License

MIT
