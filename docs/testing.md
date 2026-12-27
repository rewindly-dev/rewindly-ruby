# Testing and packaging

Run these commands from the repository root. The [Rails suite](../rails/docs/testing.md)
has a separate Gemfile and acceptance runner.

```sh
bundle install
bundle exec rake test
bundle exec rubocop
```

## Testing against the pinned daemon

[rewindly-core.json](../rewindly-core.json) pins the release version and
SHA-512 digest of each asset. The build uses `curl` to download public
[core releases](https://github.com/rewindly-dev/rewindly-core/releases)
without credentials. Choose the platform matching the host.

| RubyGems platform | Release asset |
| --- | --- |
| `aarch64-linux-gnu` | `rewindlyd-linux-aarch64` |
| `arm64-darwin` | `rewindlyd-darwin-aarch64` |
| `x86_64-linux-gnu` | `rewindlyd-linux-x86_64` |

```sh
ruby script/core.rb arm64-darwin tmp/rewindlyd
REWINDLY_TEST_SQLITE=1 REWINDLYD_PATH="$PWD/tmp/rewindlyd" bundle exec rake test
```

CI runs the client suite on Ruby 3.3, 3.4, 4.0, and 4.1 on Linux x86_64.
Ruby 4.0 and 4.1 also run the SQLite tests. Ruby 4.0 reports coverage.

## Building gems in GitHub Actions

Choose **Actions → CI → Run workflow** and select the branch to build.
The `build` job uploads all five gems as the `rewindly-gems` artifact after
running the packaged Linux executable. Pushes to main and pull requests
targeting main run the same job. These builds do not publish to RubyGems.
The separate [release workflow](../.github/RELEASING.md) handles version tags.

## Building gems locally

```sh
ruby script/build.rb
(cd rails && gem build rewindly-rails.gemspec --output ../pkg/rewindly-rails.gem)
```

The client build produces a generic gem and three platform gems in `pkg/`.
Each platform gem contains only its own verified executable. Set
`REWINDLY_CORE_DIR` to an absolute directory containing the original release
assets to build offline. The same digest checks apply. To build just the
generic client without any downloads, run `gem build rewindly.gemspec`.

At runtime, the explicit `binary:` option takes precedence, followed by
`REWINDLYD_PATH`, the packaged executable and finally `rewindlyd` on `PATH`.
The Rails gem uses the client dependency for daemon selection.
