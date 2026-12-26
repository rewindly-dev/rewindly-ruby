# Agent Instructions for rewindly-ruby

The root gem and `rails/` have separate Gemfiles and test suites. Consult
[architecture](https://github.com/rewindly-dev/rewindly-core/blob/main/docs/architecture.md)
and [testing strategy](https://github.com/rewindly-dev/rewindly-core/blob/main/docs/testing.md)
for the shared lifecycle and restoration scenarios.

## Where to make changes

- Keep the root client independent of Rails. Work in `lib/rewindly/` for
  daemon ownership, HTTP sessions, proxy configuration and SQLite connection
  hooks. Add client regressions under `test/`.
- Rails hooks, worker coordination and fixture restoration live in
  `rails/lib/rewindly/rails/`. For lifecycle changes, check teardown after
  failures and whether the adapter owns the daemon it stops.
- Reduce framework regressions to a small case under `rails/test/`. Use
  `rails/test/acceptance/` when real connections or processes are essential.

## Coding style

- Prefer the Composed Method pattern. Keep each function or method at one
  level of abstraction so the caller reads as a sequence of steps. Extract
  details into clearly named helpers when doing so makes the flow easier to follow.

## Verification

- Run `bundle exec rake test` and `bundle exec rubocop` from each affected
  gem directory. When changing shared session behavior, check both gems.
- For Rails acceptance, follow `rails/README.md` for the selected backend
  and use disposable databases. From `rails/`, run `bundle exec rake test:acceptance`
  with the relevant flags enabled. Check skips before claiming backend coverage.
- For matrix-specific failures, consult `.github/workflows/ci.yml` for Ruby
  and `.github/workflows/rails.yml` for Rails and its acceptance runner.
