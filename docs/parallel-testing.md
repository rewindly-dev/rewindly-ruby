# Parallel testing

Give each process its own test database and a unique `worker_id`. The ID
selects the proxy port. It does not change the database name. Create the
worker databases and load their schemas before starting the suite.

With a shared MySQL daemon, create a session in each worker as follows.

```ruby
worker_id = ENV.fetch("TEST_ENV_NUMBER", "0").to_i

session = Rewindly::Session.new(
  db_type: :mysql,
  control_plane: daemon.control_plane_url,
  database: "myapp_test_#{worker_id}",
  user: "root",
  password: "secret",
  worker_id: worker_id  # Worker 0 -> port 13306, Worker 1 -> port 13307, etc.
).create
```

Use `session.connection_options` for the worker's MySQL connection. Close
each worker's session when it finishes. Stop the shared daemon in the parent
after all workers exit.

For PostgreSQL, the default port starts at 15432. For [SQLite](sqlite.md),
give each worker a separate database file.
