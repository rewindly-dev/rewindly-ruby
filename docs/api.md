# Ruby API

## Rewindly::Session

```ruby
session = Rewindly::Session.new(config)
session.create            # Create session with control plane
session.setup_completed   # Signal setup complete (caches PKs for except_tables with cached: true)
session.start_test(name)  # Start tracking for a test
session.end_test          # End cleanup and return restoration metadata
session.status            # Get session status
session.with_test(name) { run_test }  # Block form of start_test/end_test

session.db_type           # Get the database type
session.proxy_port        # Get the proxy port
session.proxy_addr        # Get the proxy address
session.connection_options # Get connection options hash
session.url               # Get database connection URL
session.close             # Close session and stop proxy
```

## Rewindly::Daemon

```ruby
daemon = Rewindly::Daemon.new(**config)
daemon.start              # Start the daemon process
daemon.stop               # Stop the daemon process
daemon.running?           # Check if running
daemon.control_plane_url  # Get HTTP API URL
```
