# Agent Instructions for rewindly-ruby

Start with the [client README](README.md) or the [Rails README](rails/README.md).
The root gem and `rails/` have separate Gemfiles and test suites. Consult
[architecture](https://github.com/rewindly-dev/rewindly-core/blob/main/docs/architecture.md)
and [testing strategy](https://github.com/rewindly-dev/rewindly-core/blob/main/docs/testing.md)
for the shared lifecycle and restoration scenarios.

## Where to make changes

- Keep the root client independent of Rails. In `lib/rewindly/`, use
  `daemon.rb` for process ownership, `proxy.rb` for default ports,
  `session.rb` for HTTP sessions and proxy URLs, and `sqlite_session.rb` for SQLite
  connection hooks. Check disconnection and reconnection around restores.
- Keep packaging in `script/build.rb` and daemon verification in
  `script/core.rb`. Preserve the SHA-512 pins in `rewindly-core.json`,
  offline builds and explicit daemon path overrides.
- Rails hooks, worker coordination and fixture restoration live in
  `rails/lib/rewindly/rails/`. For lifecycle changes, check Minitest and
  RSpec teardown after failures. Verify that parallel workers use separate
  databases and proxy ports, close their sessions and leave a shared daemon
  running until its owner stops it.

## Regression tests

Follow [Ownership](https://github.com/rewindly-dev/rewindly-core/blob/main/docs/testing.md#ownership)
and the [promotion rule](https://github.com/rewindly-dev/rewindly-core/blob/main/docs/testing.md#promotion-rule).
Reduce an application failure to the smallest reproduction in the layer
that owns the behavior. Keep the application run as a compatibility check.

- Add client regressions under `test/`. Cover request encoding, response
  handling, driver options and daemon ownership here.
- Add framework regressions under `rails/test/`. Keep fixture discovery,
  dependency ordering and row restoration in the adapter. Use
  `rails/test/acceptance/` when real connections or processes are essential.
  For cleanup regressions, verify committed changes before and after teardown
  through a separate connection.
- Keep regressions for SQL tracking, transaction observation and SQLite snapshots
  in core with a minimal example that runs without Rails.

## Coding style

- Keep related lines together. Use a single blank line between logical
  groups where it improves readability.
- Prefer the Composed Method pattern. Keep each function or method at one
  level of abstraction so the caller reads as a sequence of steps. Extract
  details into clearly named helpers when doing so makes the flow easier to follow.
- Use alphabetical order by default in code and documentation unless
  dependencies require a specific order.

## Verification

- Install missing dependencies with `bundle install`. Run
  `bundle exec rake test` and `bundle exec rubocop`
  from each affected gem directory. When changing shared session behavior,
  check both gems.
- For SQLite, follow [Testing against the pinned daemon](docs/testing.md#testing-against-the-pinned-daemon).
  Set `REWINDLYD_PATH` to the verified executable and `REWINDLY_TEST_SQLITE=1`
  before running the root suite.
- For Rails acceptance, follow [Testing rewindly-rails](rails/docs/testing.md)
  for the selected backend and use disposable databases. From `rails/`, run
  `bundle exec rake test:acceptance` with the relevant flags enabled.
  Check skips before claiming backend coverage. For the full PostgreSQL and
  MySQL run, use [the strict CI runner](rails/docs/testing.md#ci-and-dependency-versions)
  with `REWINDLYD_BINARY` set to the verified executable.
- For matrix-specific failures, consult [client CI](.github/workflows/ci.yml)
  and [Rails CI](.github/workflows/rails.yml).
- For distribution changes, follow [Building gems locally](docs/testing.md#building-gems-locally)
  and check the bundled executable on the target platform.
