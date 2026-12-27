# Preserving seed data

By default, Rewindly deletes all rows from modified tables after each test. To preserve seed data while only deleting test-created rows, use `except_tables` with `cached: true`:

```ruby
# config/initializers/rewindly.rb
return unless Rails.env.test?

Rewindly::Rails.configuration.except_tables = {
  # PK caching: preserve seed data, delete only test-created rows
  "countries" => { cached: true },
  "currencies" => { cached: true },
  "locales" => { cached: true },

  # Completely exclude from cleanup (use for tables modified during tests
  # that should never be cleaned up)
  # "audit_logs" => {},
}
```

Include tables that mix seeded rows and test-created rows. For example,
if fixtures reference seeded countries and a test inserts another country,
default cleanup removes every country. The next fixture load can then fail
a foreign key check. Marking `countries` as cached keeps the seed keys.

Tables untouched by tests, such as `schema_migrations` and
`ar_internal_metadata`, normally need no configuration.

## How primary key caching works

1. When `Rewindly::Rails.setup` completes, it caches the primary key values of all rows in tables marked `cached: true`
2. After each test, instead of `DELETE FROM table`, it runs `DELETE FROM table WHERE pk NOT IN (cached_pks)`
3. This preserves your seed data while cleaning up any rows created during the test

## Requirements
- Tables must have a primary key (single or composite)
- `setup` block must be called before tests run

Caching records primary keys only. In Minitest and rspec-rails, enable
[fixture preloading](fixtures.md) to restore updated or deleted fixtures
and cached seed rows. Keep seed tables separate from fixture tables
because Rails replaces the contents of tables it loads.
See [restoration limits](fixtures.md#restoration-limits) for direct connections
and generated IDs.

## Loading seeds once

For a single process, load seeds in the test helper after the Rewindly hook
and before any tests run. A per-test `setup` callback is too late in proxy
mode because tracking has already started.

```ruby
# test/test_helper.rb
require "rewindly/rails/minitest"

class ActiveSupport::TestCase
  self.use_transactional_tests = Rewindly::Rails.transactional_tests?
end

Rewindly::Rails.setup { Rails.application.load_seed }
```

With RSpec, register the same call in a suite hook after loading
`rewindly/rails/rspec`.

```ruby
RSpec.configure do |config|
  config.before(:suite) do
    next if RSpec.world.example_count.zero?

    Rewindly::Rails.setup { Rails.application.load_seed }
  end
end
```

RSpec runs suite hooks even when filters select no examples. The guard
avoids starting a session or loading seeds for an empty partition.
At suite teardown RSpec closes the session and stops any daemon started by
the current process, including one started in `rails_helper.rb` before the
suite. Daemons owned by another process keep running.

The [selective runner](selective-testing.md) starts two processes. The
direct process runs the seed block on its ordinary connection and the proxy
process captures the seed keys. Make seed loading idempotent when they
share a database.

For process workers, move the call into [parallelize_setup](parallel-testing.md)
so each worker seeds its own database after forking.
