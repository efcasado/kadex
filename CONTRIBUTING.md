# Contributing to Kadex

Kadex welcomes focused contributions that make the protocol easier to understand as well as easier to use.

## Development setup

Install [mise](https://mise.jdx.dev/), then run:

```sh
mise install
mise setup
```

The tool versions are defined in [mise.toml](https://github.com/efcasado/kadex/blob/main/mise.toml).

## Verification

Format the code and run all checks before opening a pull request:

```sh
mix format
mise check
```

`mise check` verifies formatting, compiles with warnings as errors, runs Credo, and runs the test suite. `mise docs` builds the documentation, with warnings as errors too. CI runs both. If you cannot run a check in your environment, say so in the pull request.

## Design guidelines

- Start with observable behavior and a test that explains it.
- Keep protocol logic pure where practical.
- Put sockets, timers, and other side effects at the edges.
- Prefer direct control flow and explicit state.
- Do not add runtime dependencies without discussing the tradeoff.
- Do not add abstractions for possible future protocols before they are needed.
- Update module documentation and the README when public behavior changes.
- Keep tests readable. A test should help a new contributor understand the protocol.

## Pull requests

Keep each pull request focused on one contribution and include the tests and documentation it needs.

We use Conventional Commits for commit messages and pull request titles, such as `feat:`, `fix:`, `refactor:`, `docs:`, `test:`, `ci:`, and `chore:`. Add a `!` for a breaking change, as in `refactor!:`.

## Releases

[release-please](https://github.com/googleapis/release-please) keeps a release pull request open with the next version and its changelog, built from the commit messages on `main`. Changes that only touch `site/` don't count. Merging it tags the version and publishes the package to Hex. Until 1.0, a breaking change raises the minor version.
