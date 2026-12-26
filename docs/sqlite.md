# SQLite snapshots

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
