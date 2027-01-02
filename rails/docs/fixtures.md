# Preloading Rails fixtures

When transactional tests are disabled, Rails reloads all fixtures before every
test. Rewindly can reuse fixtures within a worker and restore only fixture
tables touched by the test. This is opt-in for Minitest and rspec-rails.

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

## Minitest

Load `rails/test_help` before `rewindly/rails/minitest`. When preloading is
enabled, Rewindly raises `ConfigurationError` before running a tracked test
if Rails fixture support is unavailable, even in a plain Minitest suite.

You can run plain `Minitest::Test` cases and `ActiveSupport::TestCase` cases
in the same suite. Each worker loads Rails fixtures on its first Rails test.
Plain tests that run earlier track writes and restore cached seeds without
loading fixtures. Once fixtures are loaded, Rewindly also restores changes
made to them by plain tests.

A plain `Minitest::Test` run inside a tracked test on the same thread shares
the outer session. Its setup and teardown run normally. Its database changes
remain visible until the outer test finishes and performs cleanup. Nested
`ActiveSupport::TestCase` runs do not share this behavior.

## RSpec

Follow the [RSpec setup](../README.md#rspec) and declare fixtures normally.

```ruby
RSpec.describe User, type: :model do
  fixtures :users

  it "changes a user" do
    users(:alice).update!(name: "Changed")
  end

  it "sees the original name" do
    expect(users(:alice).name).to eq("Alice")
  end
end
```

Only selected proxy examples participate. Consecutive examples with the same
fixture names, paths and class mappings share one load, even across groups.
Rails still initializes fixture accessors for each example. Rewindly tracks
writes in example setup, the example itself and teardown.

Switching sets loads the new set. In tables used only by the previous set,
Rewindly deletes rows by their saved primary keys. Rows added by the next
group's `before(:context)` with different keys survive this switch. Rails
still replaces the contents of tables it loads, so create rows for those
tables in `before(:example)` after fixture setup.

An rspec-rails group without fixtures uses an empty set. Returning to a previous
set evaluates its ERB again. Plain RSpec without Rails fixture support keeps its
normal cleanup. Direct and passthrough runs use Rails' usual behavior.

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

For PostgreSQL tables outside the search path, use a schema-qualified model
table name such as
`self.table_name = "other.items"`. Use the same qualification in
`except_tables` and SQL statements.

Every fixture table must have a primary key. Rails reports the inserted tables,
including join tables, during setup. Minitest evaluates fixture ERB once per
worker. Avoid fixtures that rely on fresh values for every test.

Set `REWINDLY_BENCH=1` to print each worker's fixture restoration count and
total elapsed time when its session closes. Empty restores are excluded.
