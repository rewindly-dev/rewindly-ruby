# Changelog

## 0.1.1 - 2027-01-03

### Added

- Expanded Rails acceptance tests to MySQL 8.4, 9.7 and 26.10 and
  PostgreSQL 15 through 19. Tests cover rollbacks, writes from separate
  connections, worker isolation and cleanup after an RSpec example raises
  an exception.

### Changed

- Plain `Minitest::Test` and `ActiveSupport::TestCase` tests can now run in
  the same suite with [fixture preloading](docs/fixtures.md#minitest) enabled.
  Rewindly also restores changes that plain tests make to preloaded fixtures.
- rspec-rails now honors [`config.preload_fixtures = true`](docs/fixtures.md#rspec).
  Consecutive examples with the same fixture set load it once. After each
  example, Rewindly removes inserted rows and restores updated or deleted
  fixture rows.

### Fixed

- Fixed a `NameError` when running Minitest with `preload_fixtures` enabled
  on Rails 7.0 through 7.2.

## 0.1.0 - 2026-12-26

The first release of `rewindly-rails` (0.1.0) integrates the
[`rewindly` gem](../CHANGELOG.md) with Active Record.

### Added

- Install Minitest or RSpec hooks with the Rails generator. Route Active
  Record connections through the MySQL or PostgreSQL proxy and run cleanup
  after each test.
- [Select tests](docs/selective-testing.md) with Minitest
  annotations or RSpec metadata. Run direct and proxy groups separately
  with the appropriate transactional test settings.
- Run seed setup once per worker and configure which tables to exclude or
  preserve by primary key. Rails process workers use separate sessions and
  databases.
- [Preload Active Support/Minitest fixtures](docs/fixtures.md)
  once per worker. Restore changed or deleted rows from the worker's baseline
  and skip unnecessary upserts for insert-only tables.

### Known limitations

- Proxy tests require process-based parallelism when run concurrently.
  Configure external application servers and background workers to use the
  same proxy as their test.
- Preloaded fixture tables need primary keys. Fixture ERB is evaluated during
  setup, so values do not refresh between tests.
- The Rails adapter supports MySQL and PostgreSQL. SQLite requires explicit
  session hooks in the Ruby client.
