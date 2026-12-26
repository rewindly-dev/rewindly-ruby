# Preloading Minitest fixtures

When transactional tests are disabled, Rails reloads all fixtures before every
test. Rewindly can instead load them once per worker and restore only fixture
tables touched by the test:

```ruby
# config/initializers/rewindly.rb
return unless Rails.env.test?

Rewindly::Rails.configure do |config|
  config.preload_fixtures = true
end
```

Generated columns are omitted from the saved rows. The database recomputes
them when restoring the writable columns.

Fixture tables are automatically added to `except_tables` with `cached: true`.
Rewindly starts tracking after the initial fixture load but before Rails setup
callbacks, and ends tracking after teardown callbacks. Deleted or updated
fixture rows are restored from the worker-local baseline after each test.
The atomic end response reports UPDATE/DELETE/TRUNCATE/UPSERT tables separately,
so INSERT-only fixture tables skip the baseline upsert.

## Restoration limits

- `cached: true` alone stores primary keys only. To restore updated or
  deleted seed rows, enable `preload_fixtures` and [mark the seed tables as
  cached](seed-data.md) before the worker captures its baseline.
- Only writes sent through the test session's proxy are tracked. Configure
  separate application servers and background workers to use the same proxy.
  Direct writes can persist or be lost during cleanup of a tracked table.
- Restoring rows does not rewind PostgreSQL sequences or MySQL
  `AUTO_INCREMENT` counters. Use the ID returned by the insert in assertions.

## Fixture requirements

Preloading applies to Active Support/Minitest fixtures. RSpec can share the
configuration but does not preload fixtures. For PostgreSQL tables outside
the search path, use a schema-qualified model table name such as
`self.table_name = "other.items"`. Use the same qualification in
`except_tables` and SQL statements.

Every fixture table must have a primary key. Rails evaluates fixture ERB
once per worker and reports the inserted tables, including join tables,
during setup. Avoid fixtures that rely on fresh values for every test.

A plain `Minitest::Test` run inside a tracked test on the same thread shares
the outer session. Its setup and teardown run normally. Its database changes
remain visible until the outer test finishes and performs cleanup. Standalone
plain Minitest tests still require `preload_fixtures = false`. Nested
`ActiveSupport::TestCase` runs do not share this behavior.

Set `REWINDLY_BENCH=1` to print each worker's fixture restoration count and
total elapsed time when its session closes. Empty restores are excluded.
