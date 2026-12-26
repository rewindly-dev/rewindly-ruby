# MySQL and PostgreSQL configuration

## Session Options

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

## Preserving seed rows with `except_tables`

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

Caching protects existing primary keys from cleanup. It does not undo updates or restore deleted rows.

## Daemon Options

| Option | Default | Description |
|--------|---------|-------------|
| `:binary` | `nil` | Explicit daemon path. Otherwise checks `REWINDLYD_PATH`, the bundled executable, then `rewindlyd` on `PATH`. |
| `:http_addr` | `"127.0.0.1:13000"` | HTTP API address |
| `:log_level` | `"info"` | Log level (:trace, :debug, :info, :warn, :error) |
| `:db_type` | `"mysql"` | Database type (:mysql or :postgres) |

## Database Types

Start a daemon for the matching database type before creating a session. For SQLite, see [SQLite snapshots](sqlite.md).

```ruby
# MySQL
session = Rewindly::Session.new(db_type: :mysql, database: "myapp_test", user: "root", password: "secret").create

# PostgreSQL
session = Rewindly::Session.new(db_type: :postgres, database: "myapp_test", user: "postgres", password: "secret").create
```
