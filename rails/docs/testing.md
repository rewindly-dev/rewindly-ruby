# Testing rewindly-rails

Run these commands from the `rails/` directory of the repository.

```sh
bundle install
bundle exec rake test
bundle exec rubocop
```

Use disposable databases for the acceptance tests below. Check the test
summary for skipped cases before claiming coverage of a backend.

## PostgreSQL Data-adapter Acceptance

The regular unit suite uses test doubles. A separate, self-contained acceptance
test verifies the Rails-owned full-row restoration step against PostgreSQL,
including JSONB, BYTEA, timestamps, generated columns and cascading deletes. It
does not run core proxy tests or use application models and fixtures.

Install the PostgreSQL adapter, start the core test database, then run:

```shell
REWINDLY_RAILS_ACCEPTANCE_POSTGRES=1 \
REWINDLY_RAILS_ACCEPTANCE_DATABASE_URL=postgresql://rewindly:rewindly@127.0.0.1:5432/rewindly_test \
bundle exec rake test:acceptance
```

Core owns transaction observation, cleanup, and restoration metadata. This
acceptance owns only Active Record baseline capture, typed serialization,
dependency ordering, and UPSERT restoration.

## Parallel Process Lifecycle Acceptance

The same two fork tests run on PostgreSQL and MySQL. In the first, the
parent starts one daemon and two workers create independent sessions on
separate databases and proxy ports. Only the parent stops the daemon.

In the second, the parent starts a test before forking. The child uses the
inherited session with a new HTTP connection and opens a fresh database
connection to the same proxy. The parent verifies that the child's committed
row is visible before cleanup and gone afterwards.

Both backends also boot a Rails application with the Rewindly Railtie.
The tests run two concurrent Rails `parallelize` workers, check each
worker's database and proxy port, and verify that teardown closes both
sessions. A separate process reuses a running daemon and checks committed
writes through Minitest. The RSpec suite checks cleanup both with and
without fixtures loaded through `rspec-rails`. It counts fixture inserts with
preloading on and off, switches fixture sets, runs selected proxy examples
and verifies restored rows from a separate connection. If one table has no
primary key, the suite checks that the entire fixture load rolls back and
the next example runs normally. It also checks that cached seeds survive
fixture changes. The switch removes related parent and child fixtures by
UUID and composite key while preserving rows created in `before(:context)`.

The fixture order test runs 24 groups individually and all 576 ordered pairs.
It combines three fixture choices (none or one of two tables), an optional
`before(:context)` insert and four example operations (no write, insert,
update or delete). Each group checks its initial rows and the state after
cleanup. The suite runs 1,176 examples in one rspec-rails process.

On MySQL, both `mysql2` and Trilogy run the default hooks and Minitest fixture
preloading. Tests cover database-qualified updates, generated columns and
removal of the socket setting when connecting through the proxy.

To run MySQL tests, install the MySQL client development headers and enable
the optional adapter for the current shell.

```sh
export BUNDLE_WITH=mysql
bundle install
```

Both users need permission to create and drop temporary databases. Set the
MySQL URL to include MySQL in the local parallel suite.

```shell
REWINDLY_RAILS_ACCEPTANCE_PARALLEL=1 \
REWINDLY_RAILS_ACCEPTANCE_DATABASE_URL=postgresql://rewindly:rewindly@127.0.0.1:5432/postgres \
REWINDLY_RAILS_ACCEPTANCE_MYSQL_URL=mysql://root:root@127.0.0.1:3306/rewindly_test \
REWINDLYD_PATH=/path/to/rewindlyd \
bundle exec rake test:acceptance_parallel
```

## Selective Connection Acceptance

The default Minitest and RSpec suites each run two tests without explicit
setup against temporary PostgreSQL databases. A separate acceptance test
runs the selective runner with ordinary fixtures, seeded rows and preloading.
It checks direct transaction rollback, real committed proxy writes,
setup and teardown cleanup, and reuse of the same pool and physical connection
across tests. The schema tests verify that cascading deletes restore child
rows outside the search path and that unqualified writes do not restore
hidden tables with the same name. The PostgreSQL role must be allowed to
create databases.

```sh
REWINDLY_RAILS_ACCEPTANCE_SPLIT=1 \
REWINDLY_RAILS_ACCEPTANCE_DATABASE_URL=postgresql://postgres:postgres@127.0.0.1:5432/postgres \
REWINDLYD_PATH=/path/to/rewindlyd \
bundle exec rake test:acceptance_split
```

## CI and Dependency Versions

CI checks the minimum Ruby 3.1 and Rails 7.0 combination with the Ruby
client, the default Minitest and RSpec hooks, and fixture preloading and
restoration in both frameworks against PostgreSQL.
CI runs the unit suite on every combination of Ruby 3.3, 3.4, and 4.0
with Rails 7.2, 8.0, and 8.1, plus Ruby 4.1 with Rails 8.1.

The Rails 8.1 acceptance suite runs on Ruby 3.4 with MySQL 8.4 and
PostgreSQL 17. Ruby 4.1 covers MySQL 8.4, 9.7 and 26.10 and PostgreSQL
15 through 19. Each job creates disposable services and uses the
[verified core release](../../docs/testing.md#testing-against-the-pinned-daemon).
Bundler uses the Ruby client from the parent directory of this checkout.

`RAILS_VERSION=8.0`, for example, constrains both Active Record and Railties to
the 8.0 patch series. CI removes its development lockfile before resolving each
matrix entry and verifies the loaded versions. Use a separate checkout to
resolve another Rails version without changing your development lockfile.

To run the same strict acceptance entry point locally, use a dedicated
PostgreSQL database, a MySQL test database, users with database creation
and deletion privileges. Run from `rails/`, replacing `arm64-darwin` with
the platform for your host.

```sh
export BUNDLE_WITH=mysql
bundle install
ruby ../script/core.rb arm64-darwin tmp/rewindlyd
REWINDLY_RAILS_ACCEPTANCE_POSTGRES=1 \
REWINDLY_RAILS_ACCEPTANCE_PARALLEL=1 \
REWINDLY_RAILS_ACCEPTANCE_SPLIT=1 \
REWINDLY_RAILS_ACCEPTANCE_DATABASE_URL=postgresql://rewindly_ci:rewindly_ci@127.0.0.1:5432/rewindly_rails_ci \
REWINDLY_RAILS_ACCEPTANCE_MYSQL_URL=mysql://root:rewindly_ci@127.0.0.1:3306/rewindly_rails_ci \
REWINDLYD_BINARY="$PWD/tmp/rewindlyd" \
bundle exec ruby script/ci/acceptance
```

This command requires every acceptance test to run without skips. It fails on
missing configuration, an incomplete summary, or a timeout (180 seconds by
default; override with `REWINDLY_RAILS_ACCEPTANCE_TIMEOUT`). Each run gets a
directory under `tmp/ci-acceptance`, or `REWINDLY_RAILS_ACCEPTANCE_LOG_DIR`, with
the test transcript, `summary.json`, daemon PID records and logs, and parallel
worker results. The runner terminates its subprocess group on completion,
failure, interruption, or timeout. GitHub CI uploads these artifacts, plus
PostgreSQL diagnostics on failure.
