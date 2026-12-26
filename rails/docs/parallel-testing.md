# Parallel testing with Rails

Use process workers for proxy tests. Thread parallelization is unsupported.
Each worker uses its own test database, session and proxy port.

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

The default proxy ports start at 13306 for MySQL and 15432 for PostgreSQL.
To preserve rows loaded by the example, configure [seed data caching](seed-data.md).
