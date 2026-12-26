# rewindly-rails

[Rewindly](https://github.com/rewindly-dev/rewindly-core) tracks writes through
a database proxy and cleans up after each Minitest test or RSpec example,
including committed writes. The Rails integration manages the daemon, Active
Record connections and test hooks.

## Requirements

- Ruby 3.1+ and Rails 7.0+.
- A dedicated MySQL or PostgreSQL test database. For SQLite, use the
  [Ruby client's snapshot hooks](../docs/sqlite.md).
- The [Ruby client](../README.md) includes `rewindlyd` on Apple Silicon and
  glibc Linux (ARM64 or x86_64). With the generic gem, set `REWINDLYD_PATH`
  or put `rewindlyd` on your `PATH`.

## Installation

Add the gem to your Gemfile.

```ruby
group :test do
  gem "rewindly-rails", require: "rewindly/rails"
end
```

Run the generator in the test environment to create
`config/initializers/rewindly.rb` and update the detected test helper.

```sh
bundle install
RAILS_ENV=test bin/rails generate rewindly:rails:install
```

## Quick start

Check the `test` entry in `config/database.yml`. Normal connection pools work.
Use a dedicated database because cleanup deletes **all rows in modified
tables** by default. Configure [seed data](docs/seed-data.md) if needed.
Check [what fixture restoration covers](docs/fixtures.md#restoration-limits)
before modifying existing rows.

```yaml
test:
  adapter: postgresql  # or mysql2 / trilogy
  database: myapp_test
  pool: 5
```

Check the generated settings for your framework. If you use both frameworks,
the generator updates Minitest first. Add the RSpec settings manually.

### Minitest

In `test/test_helper.rb`, after loading `rails/test_help`, include the following.

```ruby
require "rewindly/rails/minitest"

class ActiveSupport::TestCase
  self.use_transactional_tests = Rewindly::Rails.transactional_tests?
end
```

Run `bin/rails test`.

### RSpec

In `spec/rails_helper.rb`, after loading `rspec/rails`, use the following setting.

```ruby
require "rewindly/rails/rspec"

RSpec.configure do |config|
  config.use_transactional_fixtures = Rewindly::Rails.transactional_tests?
end
```

Run `bundle exec rspec`.

By default every test uses the proxy with Rails transactions disabled.
To keep ordinary tests transactional and proxy only tagged tests, use
[selective testing](docs/selective-testing.md). Use process workers for
parallel proxy tests. Thread parallelization is unsupported.

## Documentation

- [Configuration](docs/configuration.md) covers connection settings, custom schemas and manual control.
- [Fixtures](docs/fixtures.md) explains how to preload and restore Minitest fixtures.
- [Parallel testing](docs/parallel-testing.md) sets up a database per worker.
- [Seed data](docs/seed-data.md) preserves selected primary keys during cleanup.
- [Selective testing](docs/selective-testing.md) covers annotations and the `rewindly-test` runner.
- [Testing the gem](docs/testing.md) covers unit tests, database acceptance tests and CI.

## License

[MIT](LICENSE)
