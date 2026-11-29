# Contributing

## Development setup

Fork `bitflyer-tools/bitflyer-cli` on GitHub and clone your fork. From the
repository root, use the Ruby version in `.ruby-version` and install
the Bundler version recorded in `Gemfile.lock`.

```sh
gem install bundler -v 4.1.0
bundle install
```

## Checks

Run the same commands as CI from the repository root.

```sh
bundle exec rspec
bundle exec rubocop
gem build bitflyer-cli.gemspec
bash test/release_bump.sh
```

The specs use client doubles and run without bitFlyer API credentials.

To apply the formatting rules checked by CI, run:

```sh
bundle exec rubocop --fix-layout
```

CI runs RSpec with the default Gemfile on Ruby 3.3.14. It also runs RSpec
with coverage on Ruby 3.3.14 and the version in `.ruby-version`. To run the
coverage check locally, use the coverage Gemfile:

```sh
BUNDLE_GEMFILE=gemfiles/with_coverage/Gemfile bundle install
BUNDLE_GEMFILE=gemfiles/with_coverage/Gemfile COVERAGE=true bundle exec rspec
```

When changing shared dependencies, update both lockfiles.

## Pull requests

Create a branch for your change. Add or update specs when changing behavior,
and update any documentation affected by the change. Run the checks before
pushing your branch to your fork.

Open a pull request against `bitflyer-tools/bitflyer-cli` with a Conventional
Commit title, such as `docs: clarify installation instructions`. Describe what
changed, why, and which checks you ran. Follow the
[Code of Conduct](CODE_OF_CONDUCT.md).

## Releasing

Prepare the gem version, refresh both project lockfiles, and add the matching
version section to `CHANGELOG.md` in a release preparation pull request.
After merging, push a tag of the form `vMAJOR.MINOR.PATCH` on the release commit.
The workflow checks that the tag matches the gem version, copies the changelog
section to the run summary, and publishes the gem to RubyGems.org.
