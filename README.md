# rewindly-ruby

[Rewindly](https://github.com/rewindly-dev/rewindly-core) cleans up database
writes between tests, even when application code commits a transaction.
MySQL and PostgreSQL clients connect through a proxy. [SQLite](docs/sqlite.md)
uses file snapshots and explicit connection hooks.

Using Rails with MySQL or PostgreSQL? Start with [rewindly-rails](rails/README.md)
for automatic Minitest and RSpec hooks.

## Requirements

- Ruby 3.1 or later and a driver for your database.
- A dedicated test database. By default, cleanup deletes **all rows in
  modified tables** on MySQL and PostgreSQL.
- The platform gems include `rewindlyd` for Apple Silicon and glibc Linux
  (ARM64 or x86_64). With the generic gem, set `REWINDLYD_PATH` or install
  `rewindlyd` on your `PATH`.

CI targets MySQL 8.4 and 9.7 LTS, MySQL 26.10 Innovation, PostgreSQL
15 through 19, and file-backed SQLite. SQL coverage follows upstream
support, with the latest Innovation series replacing its predecessor.

## Installation

Add the client and your driver to the Gemfile and run `bundle install`.
For example, with MySQL use the following gems.

```ruby
group :test do
  gem "mysql2"
  gem "rewindly"
end
```

You can also install the client directly with `gem install rewindly`.

## Quick start

Create an empty MySQL database named `myapp_test` on localhost, port 3306.
Save this as `smoke.rb` and run `bundle exec ruby smoke.rb` with
`MYSQL_USER` and `MYSQL_PASSWORD` set for your test database.

```ruby
require "mysql2"
require "rewindly"

daemon = Rewindly::Daemon.new(db_type: :mysql).start
begin
  session = Rewindly::Session.new(
    control_plane: daemon.control_plane_url,
    database: "myapp_test",
    db_type: :mysql,
    password: ENV.fetch("MYSQL_PASSWORD"),
    user: ENV.fetch("MYSQL_USER")
  ).create

  client = Mysql2::Client.new(session.connection_options)
  client.query("CREATE TABLE IF NOT EXISTS notes (id INT PRIMARY KEY)")
  session.setup_completed

  session.with_test("insert a note") do
    client.query("INSERT INTO notes VALUES (1)")
  end
  raise "cleanup failed" unless client.query("SELECT * FROM notes").count.zero?
ensure
  begin
    client&.close
    session&.close
  ensure
    daemon.stop
  end
end
```

Reuse the session for the suite. Wrap each test in `with_test` so cleanup
also runs if an assertion fails. The example leaves the empty table in place.

## Documentation

- [API](docs/api.md) covers daemon and session lifecycles.
- [Configuration](docs/configuration.md) covers PostgreSQL, MySQL, ports and seed data.
- [Parallel testing](docs/parallel-testing.md) isolates workers by database and port.
- [SQLite](docs/sqlite.md) walks through snapshot setup and connection hooks.
- [Testing and packaging](docs/testing.md) explains how to verify and build the gems.

## License

[MIT](LICENSE)
