# Running only annotated tests through the proxy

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

## Minitest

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

## RSpec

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

## Filters and process modes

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
hard-coded `false` with [the transaction setting in the quick start](../README.md#quick-start).

Rails process workers continue to use separate worker databases and sessions.
Proxy tests cannot use thread parallelization. Run the direct and proxy modes
sequentially when they share a database, as the runner does. An embedded
system-test app shares the process connection pool; separately launched app
servers or job workers still need their own proxy connection configuration.
