# Changelog

## Unreleased

### Added

- Added SQLite tests that verify rolled-back inserts leave the baseline
  intact and restoring one worker's database preserves another worker's
  committed changes.

## 0.1.0 - 2026-12-26

The first release of the `rewindly` gem (0.1.0) provides a Ruby client for
`rewindlyd`. The [Rails integration](rails/CHANGELOG.md) ships separately.

### Added

- Manage a local daemon with `Rewindly::Daemon` or connect to a running
  daemon with `Rewindly::Session`.
- Create MySQL and PostgreSQL sessions, build proxy connection options or
  URLs, inspect status and track individual tests. Assign each parallel
  worker a distinct database and proxy port.
- Exclude tables from cleanup or cache their seed keys. Set or update
  table policies with `setup_completed(except_tables: ...)` after loading
  fixtures.
- Read `restore_tables` and `restore_all_dependents` from `end_test` to
  identify rows that may need restoration.
- Use [SQLite file snapshots](docs/sqlite.md) with application
  callbacks that disconnect and reconnect around snapshot operations.

### Known limitations

- SQL primary-key caching preserves keys only. Applications that change or
  delete existing rows must retain the original data and restore it themselves
  or use an adapter that does so.
- SQLite needs a separate file per worker. If restoration fails, keep
  connections closed and retry `end_test` after resolving the error.
