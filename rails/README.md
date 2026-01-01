# rewindly-rails

Rails integration for [Rewindly](https://github.com/rewindly-dev/rewindly-core), the database proxy for clean-state testing.

This gem provides automatic test hooks for Minitest and RSpec, making it easy to use Rewindly with Rails applications.

## Installation

Add to your Gemfile:

```ruby
group :test do
  gem "rewindly-rails"
end
```

Then run the install generator:

```bash
rails generate rewindly:install
```

This will:
- Create `config/initializers/rewindly.rb` for configuration
- Auto-detect RSpec or Minitest and add the require to your test helper

## Configuration

### Required Settings

Rewindly requires specific database settings in `config/database.yml`:

```yaml
test:
  adapter: postgresql  # or mysql2
  database: myapp_test
  pool: 5              # Normal connection pools are supported
```

Configure transactional tests according to the process mode in your test helper:

```ruby
# For Minitest (test/test_helper.rb)
class ActiveSupport::TestCase
  self.use_transactional_tests = Rewindly::Rails.transactional_tests?
end

# For RSpec (spec/rails_helper.rb)
RSpec.configure do |config|
  config.use_transactional_fixtures = Rewindly::Rails.transactional_tests?
end
```

Load `rewindly/rails/minitest` or `rewindly/rails/rspec` before this setting.
In the default mode, transactions are disabled and every test uses Rewindly,
preserving the existing behavior. The selective runner below enables normal
Rails transactions in the direct process and disables them in the proxy process.

### Proxy Only Annotated Tests

Use `rewindly-test` to run ordinary tests directly and annotated tests through
Rewindly:

```sh
# Minitest / Rails
bundle exec rewindly-test bin/rails test

# RSpec
bundle exec rewindly-test bundle exec rspec
```

The command starts two fresh processes **sequentially**: first untagged tests
with the normal database connection, then `rewindly` tests with the proxy.
Each process keeps its connection pool for the suite. The mode is selected
before application boot; annotations select tests, without switching database
connections between individual tests. A failure in either process makes the
command fail, and both partitions run unless interrupted.

For Minitest, annotate a test with `rewindly_test`, mark an existing method,
or mark a whole class:

```ruby
require "test_helper"

class PaymentTest < ActiveSupport::TestCase
  test "validates an amount" do
    # Direct DB connection and normal transactional fixtures.
  end

  rewindly_test "commits a payment" do
    # Proxy connection and Rewindly cleanup, including setup/teardown writes.
  end

  def test_multiple_connections
    # Proxy connection and Rewindly cleanup.
  end
  rewindly :test_multiple_connections
end

class CheckoutSystemTest < ApplicationSystemTestCase
  rewindly # All tests in this class and its descendants use Rewindly.
end
```

For RSpec, use example or group metadata:

```ruby
RSpec.describe Payment do
  it "validates an amount" do
    # Direct DB connection and normal transactional fixtures.
  end

  it "commits a payment", :rewindly do
    # Proxy connection and Rewindly cleanup.
  end
end

RSpec.describe "checkout", :rewindly do
  # All examples inherit the tag. A nested `rewindly: false` opts out.
end
```

Existing test-name, file/line, and RSpec tag filters narrow the selected
partition. For example:

```sh
bundle exec rewindly-test bin/rails test test/models/payment_test.rb
bundle exec rewindly-test bundle exec rspec spec/models/payment_spec.rb --tag smoke
```

To run only one partition, set the mode explicitly:

```sh
REWINDLY_TEST_MODE=direct bin/rails test
REWINDLY_TEST_MODE=proxy bundle exec rspec
```

Without `REWINDLY_TEST_MODE` (or with `all`), all tests use the existing
suite-wide Rewindly configuration, regardless of annotations. The direct mode
disables the daemon, sessions, proxy reconnection, and fixture preloading even
if Rewindly is explicitly enabled in the initializer. The proxy mode requires
an enabled PostgreSQL or MySQL configuration. The install generator adds the
mode-aware transactional setting; existing applications should replace their
hard-coded `false` with the helper shown above.

Rails process workers continue to use separate worker databases and sessions.
Proxy tests cannot use thread parallelization. Run the direct and proxy modes
sequentially when they share a database, as the runner does. An embedded
system-test app shares the process connection pool; separately launched app
servers or job workers still need their own proxy connection configuration.

### Basic Setup

For simple test suites without seed data:

```ruby
# test/test_helper.rb
require "rewindly/rails/minitest"
```

Rewindly will automatically:
- Start the daemon before your test suite
- Wrap each test with start/end hooks for cleanup
- Stop the daemon after your test suite

### Setup with Seed Data

If you have seed data that should persist across tests, use the `setup` block. Note that `Rewindly::Rails.setup` should only be called once, so use a guard:

```ruby
# test/test_helper.rb
require "rewindly/rails/minitest"

class ActiveSupport::TestCase
  self.use_transactional_tests = Rewindly::Rails.transactional_tests?

  @@rewindly_setup_done = false

  setup do
    unless @@rewindly_setup_done
      Rewindly::Rails.setup do
        Rails.application.load_seed
      end
      @@rewindly_setup_done = true
    end
  end
end
```

For parallel tests, use `parallelize_setup` instead (see below).

### Parallel Testing

For Rails parallel testing with `parallelize`, use `parallelize_setup`:

```ruby
# test/test_helper.rb
require "rewindly/rails/minitest"

class ActiveSupport::TestCase
  self.use_transactional_tests = Rewindly::Rails.transactional_tests?

  parallelize(workers: :number_of_processors)

  parallelize_setup do |worker|
    Rewindly::Rails.setup do
      # Seed data for this worker
      Rails.application.load_seed
    end
  end
end
```

Each worker gets its own proxy port (13306, 13307, 13308, ...).

## Preserving Seed Data (PK Caching)

By default, Rewindly deletes all rows from modified tables after each test. To preserve seed data while only deleting test-created rows, use `except_tables` with `cached: true`:

```ruby
# config/initializers/rewindly.rb
Rails.application.config.rewindly.except_tables = {
  # PK caching: preserve seed data, delete only test-created rows
  "countries" => { cached: true },
  "currencies" => { cached: true },
  "locales" => { cached: true },

  # Completely exclude from cleanup (use for tables modified during tests
  # that should never be cleaned up)
  # "audit_logs" => {},
}
```

Note: Tables like `schema_migrations` and `ar_internal_metadata` don't need to be listed here. Rewindly only tracks tables that are actually modified during tests (INSERT/UPDATE/DELETE). Tables that aren't modified won't be cleaned up.

**How PK Caching Works:**

1. When `Rewindly::Rails.setup` completes, it caches the primary key values of all rows in tables marked `cached: true`
2. After each test, instead of `DELETE FROM table`, it runs `DELETE FROM table WHERE pk NOT IN (cached_pks)`
3. This preserves your seed data while cleaning up any rows created during the test

**Requirements:**
- Tables must have a primary key (single or composite)
- `setup` block must be called before tests run

## Preloading Minitest Fixtures

When transactional tests are disabled, Rails reloads all fixtures before every
test. Rewindly can instead load them once per worker and restore only fixture
tables touched by the test:

```ruby
Rewindly::Rails.configure do |config|
  config.preload_fixtures = true
end
```

Fixture tables are automatically added to `except_tables` with `cached: true`.
Rewindly starts tracking after the initial fixture load but before Rails setup
callbacks, and ends tracking after teardown callbacks. Deleted or updated
fixture rows are restored from the worker-local baseline after each test.
The atomic end response reports UPDATE/DELETE/TRUNCATE/UPSERT tables separately,
so INSERT-only fixture tables skip the baseline upsert.

This option currently applies to Active Support/Minitest fixtures. Every
fixture table must have a primary key. Fixture ERB is evaluated once per worker
rather than once per test, so fixtures that intentionally produce a new value
on every load should not use this option.

Set `REWINDLY_BENCH=1` to print each worker's fixture restoration count and
total elapsed time when its session closes. Empty restores are excluded.

## Configuration Options

Create `config/initializers/rewindly.rb`:

```ruby
Rails.application.config.rewindly.tap do |config|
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

  # Load Minitest fixtures once per worker (default: false)
  config.preload_fixtures = true
end
```

### PostgreSQL with Custom Schema

If your Rails application uses a custom schema:

```yaml
# config/database.yml
test:
  adapter: postgresql
  database: myapp_test
  schema_search_path: "core,public"  # Auto-detected by Rewindly
```

## Manual Control

For advanced use cases:

```ruby
# Start/stop manually
Rewindly::Rails.start
Rewindly::Rails.stop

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
```

## How It Works

1. **Before Suite**: Starts `rewindlyd` daemon
2. **Setup**: Creates session, reconnects ActiveRecord through proxy, optionally caches PKs
3. **Around Each Test**: Calls `start_test` / `end_test` to track and cleanup tables
4. **After Suite**: Closes session and stops daemon

The proxy intercepts all database queries and tracks table modifications. At the end of each test, it cleans up modified tables (using PK cache if configured).

## Requirements

- Ruby 3.1+
- Rails 7.0+
- `rewindlyd` binary (from [rewindly-core](https://github.com/rewindly-dev/rewindly-core))
- PostgreSQL or MySQL (SQLite not supported)

## PostgreSQL Data-adapter Acceptance

The regular unit suite uses test doubles. A separate, self-contained acceptance
test verifies the Rails-owned full-row restoration step against PostgreSQL,
including JSONB, BYTEA, timestamps, and an `ON DELETE CASCADE` dependency. It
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

The Rails framework adapter also has a small process acceptance test. It starts
one daemon in the parent, forks two workers, and verifies that each worker uses
an independent database, session, and proxy port. Worker teardown closes only
its session; the parent keeps the daemon alive until both workers have exited.

The PostgreSQL user must be allowed to create temporary databases:

```shell
REWINDLY_RAILS_ACCEPTANCE_PARALLEL=1 \
REWINDLY_RAILS_ACCEPTANCE_DATABASE_URL=postgresql://rewindly:rewindly@127.0.0.1:5432/postgres \
REWINDLYD_PATH=/path/to/rewindlyd \
bundle exec rake test:acceptance_parallel
```

This acceptance is synthetic and does not depend on an application suite,
application models, or fixtures.

## Selective Connection Acceptance

A separate acceptance runs the selective runner against a temporary PostgreSQL
database. It checks direct transaction rollback, real committed proxy writes,
setup and teardown cleanup, and reuse of the same pool and physical connection
across tests. It exercises both ordinary and preloaded fixtures, then drops
the temporary database. The PostgreSQL role must be allowed to create databases:

```sh
REWINDLY_RAILS_ACCEPTANCE_SPLIT=1 \
REWINDLY_RAILS_ACCEPTANCE_DATABASE_URL=postgresql://postgres:postgres@127.0.0.1:5432/postgres \
REWINDLYD_PATH=/path/to/rewindlyd \
bundle exec rake test:acceptance_split
```

## CI and Dependency Versions

CI runs the unit suite on Ruby 3.3 and 3.4 with Rails 7.2, 8.0, and 8.1,
keeps the RuboCop job, and runs all four PostgreSQL acceptance tests in a
separate job. The acceptance job creates its own PostgreSQL 17 service and
builds `rewindlyd` from a pinned core checkout. It does not use an application
database.

Bundler uses the Ruby client from the parent directory of this checkout.
The PostgreSQL acceptance workflow checks out the private core repository
at `REWINDLY_CORE_REF`. The default is
`289ed36e5d435752386ce008f37b67e4d54ba4c6`. A ref override must support
boolean `passthrough` and atomic restoration metadata from
`POST /sessions/:port/test/end`.

Set the `REWINDLY_CORE_TOKEN` Actions secret in `rewindly-ruby` to a token
with Contents read access to `rewindly-core`. To run acceptance tests on
Dependabot pull requests, configure the same name as a Dependabot secret.

`RAILS_VERSION=8.0`, for example, constrains both Active Record and Railties to
the 8.0 patch series. CI removes its development lockfile before resolving each
matrix entry and verifies the loaded versions. Use a separate checkout to
resolve another Rails version without changing your development lockfile.

To run the same strict acceptance entry point locally, use a dedicated
PostgreSQL database whose role can create temporary databases, and a
protocol-compatible source-built daemon. Run from `ruby/rails` with the
core repository checked out next to `ruby`:

```sh
(cd ../../core && cargo build --locked --bin rewindlyd)
REWINDLY_RAILS_ACCEPTANCE_POSTGRES=1 \
REWINDLY_RAILS_ACCEPTANCE_PARALLEL=1 \
REWINDLY_RAILS_ACCEPTANCE_SPLIT=1 \
REWINDLY_RAILS_ACCEPTANCE_DATABASE_URL=postgresql://rewindly_ci:rewindly_ci@127.0.0.1:5432/rewindly_rails_ci \
REWINDLYD_BINARY="$PWD/../../core/target/debug/rewindlyd" \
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

## Related Gems

- [rewindly](../) - Core Ruby client

## License

MIT
