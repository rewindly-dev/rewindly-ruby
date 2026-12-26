# Releases

Pushing a release tag runs tests and builds an artifact. Only the public
`rewindly-dev/rewindly-ruby` repository can publish it to RubyGems, after
approval in the `release` environment.

## After making the repository public

1. In Settings → Environments, create `release` and enable Required reviewers.
   Select the maintainer. For a solo maintainer, leave Prevent self-review
   unchecked so the tag author can approve. Disable administrator bypass.
2. Under Deployment branches and tags, allow only the tag patterns below.
   Protect those tags with a repository ruleset and review workflow changes.
3. Configure the registry as described below. Always specify the environment
   in the registry so a job omitting it cannot use that trust relationship.

## Release review

Update the version and changelog, wait for CI on main, then tag that reviewed
commit. In Actions, verify the tag, commit, workflow and packaged files before
approving the `release` deployment. Approval publishes the uploaded artifact
using OIDC. No long-lived registry token is needed in GitHub.

If a push fails partway through, rerun the failed publish job to reuse the
approved artifacts. The job skips a published version and platform only when
the SHA-256 digest matches. Investigate any mismatch before releasing again.

## Core release

Update the version and all SHA-512 digests in `rewindly-core.json` together.
Follow [Testing and packaging](../docs/testing.md) to check all four client
gems locally. The client tag packages the generic gem and three platform
gems in one artifact. The Rails tag packages only the Rails integration.
Verify redistribution of the core binaries is approved before tagging the client.

## RubyGems

Allow both tag patterns. Each tag releases one gem. Publish the client before
any Rails version that depends on it.

| Tag pattern | Example | Gem | Version file |
| --- | --- | --- | --- |
| `v*` | `v0.1.0` | `rewindly` | `lib/rewindly/version.rb` |
| `rails-v*` | `rails-v0.1.0` | `rewindly-rails` | `rails/lib/rewindly/rails/version.rb` |

For each new gem, create a [pending trusted publisher](https://guides.rubygems.org/trusted-publishing/)
under the intended owner's RubyGems profile. For existing gems, configure
the publisher on the gem. Use `rewindly-dev/rewindly-ruby`, workflow
`release.yml`, environment `release`. Set the repository Actions variable
`RUBYGEMS_OWNER_ID` to the numeric ID on the Pending Trusted Publishers page
for first publication. Both gems assume the same initial owner.

Review local API keys separately. Remove push access from keys that only need
to list gems. GitHub approval does not restrict independent RubyGems credentials.
