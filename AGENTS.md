# AGENTS.md

Guidance for AI coding agents working on Kadex. For human contributors, see
[CONTRIBUTING.md](CONTRIBUTING.md). For project overview and usage, see
[README.md](README.md).

## Build & test commands

This project uses [mise](https://mise.jdx.dev/) tasks, not raw `mix` commands.
Tool versions are pinned in [mise.toml](mise.toml).

```sh
mise setup   # first-time: install hex/rebar, fetch deps
mise test    # run test suite with warnings as errors
mise check   # format check + compile + credo + test — run before every commit
mise docs    # generate ExDoc documentation, with warnings as errors
```

Always run `mise check` before committing, and `mise docs` when you change
documentation. CI runs both.

## Project architecture

Kadex is a Kademlia distributed hash table library for Elixir. The module
hierarchy separates pure protocol logic from side effects:

| Module | Role |
|---|---|
| `Kadex` | Public API — lookups and writes run in the calling process |
| `Kadex.Lookup` | Runs the iterative lookup in the calling process |
| `Kadex.Replicas` | Gets, puts, deletes, repairs and handoffs: everything about the copies of an entry |
| `Kadex.Server` | GenServer owning routing table, transport, and store; sends requests and answers peers |
| `Kadex.Maintenance` | Bootstrap, refresh and repair rounds and the handoff on stop, run in tasks the node starts |
| `Kadex.Options` | The node's options: validation and generated docs |
| `Kadex.Telemetry` | Builds and emits every telemetry event |
| `Kadex.Shortlist` | Pure state machine that decides whom a lookup asks next (α=3 concurrent) |
| `Kadex.RoutingTable` | The node's contacts, in 160 k-buckets (k=20 default) |
| `Kadex.ID` | 160-bit node/key identifiers, XOR distance metric |
| `Kadex.Contact` | `{id, endpoint}` peer reference |
| `Kadex.Transport` | Behaviour; `DistributedErlang` (default), `LocalProcess` (in-VM) and `UDP` (network) impls |
| `Kadex.Store` | Behaviour for storage backends (`Map` by default), and the rules for entries |
| `Kadex.Message` | The messages nodes exchange: `{request_id, sender_id, body}` |

Pure modules (`ID`, `RoutingTable`, `Shortlist`, `Store`) are the easiest entry
point — each is tested in isolation with property tests. `Kadex.Server` ties
them to transports and timers.

## Code style

Follow the design guidelines in [CONTRIBUTING.md](CONTRIBUTING.md). Key
invariants for agents:

- **Protocol logic is pure.** Sockets, timers, and side effects stay at the
  edges (in `Kadex.Server`, `Kadex.Lookup`, `Kadex.Replicas` or transport
  implementations).
- **No new runtime dependencies** without explicit discussion of the tradeoff.
- **No abstractions for hypothetical future protocols.** Build what is needed
  now.
- **Tests should be readable.** A test should help a new contributor
  understand the protocol, not just assert behavior.
- **Conventional Commits** for commit messages and PR titles, as in
  [CONTRIBUTING.md](CONTRIBUTING.md#pull-requests).

## Testing patterns

- Tests live in `test/kadex/`, mirroring the `lib/kadex/` structure. Most tests
  of `Kadex.Server` are in `test/kadex/server/`, split by topic.
- Shared test support modules are in `test/support/`. `Kadex.ServerCase` tests
  one node whose peers are all played by the test.
- Property-based tests use [StreamData](https://hex.pm/packages/stream_data).
- Doctests in module documentation serve as executable usage examples.

## Domain guardrails

- Node IDs and keys are **160 bits (20 bytes)**. Use `Kadex.ID.from_key/1` to
  derive a key from an arbitrary binary via SHA-256.
- Default `k=20` (bucket size), `alpha=3` (lookup concurrency). These come
  from the Kademlia paper — do not change without understanding why.
- Values expire via TTL. Deletes write **tombstones** with their own independent
  TTL. A live tombstone blocks all puts for that key.
- The routing table has **160 fixed buckets**, not a splitting tree.
  This is a deliberate simplification — see the guide.

## Interactive demo

A browser-based playground lives in [`site/`](site/README.md) — real Kadex
nodes running via Popcorn's OTP/Wasm VM. Live at
[efcasado.github.io/kadex](https://efcasado.github.io/kadex/). See
[`site/README.md`](site/README.md) for full details.

- **Local dev:** `cd site && mise run dev` (serves on loopback)
- **Check:** `cd site && mise run check` (JS + Elixir tests + build)
- **E2E:** `cd site && mise run test:e2e` (Playwright: Chromium, Firefox, WebKit)
- **Screenshots:** `cd site && npm run capture` regenerates `site/docs/*.png`

The demo depends on the root library through a path dependency in
`site/wasm/`. Changes to public API, telemetry events, or store behavior
may require corresponding updates in `site/src/` and `site/wasm/`.

### Demo PRs

PRs that change the demo's visual appearance or user interactions **must
include screenshots** showing both desktop and mobile rendering. Use
`npm run capture` to regenerate, or take them manually from the local dev
server. This helps reviewers verify responsive layout and interaction
changes without pulling the branch.

## Upstream references

- **Protocol:** [Kademlia paper](https://pdos.csail.mit.edu/~petar/papers/maymounkov-kademlia-lncs.pdf)
  (Maymounkov & Mazières, 2002) — the canonical specification.
- **Deviations:** [guides/how-kadex-works.md](guides/how-kadex-works.md)
  documents every place Kadex departs from the paper and why. **Read this
  before changing protocol behavior** — what looks like a bug may be a
  deliberate design decision.
- **Production reference:** [BEP5](http://www.bittorrent.org/beps/bep_0005.html)
  (BitTorrent DHT) — the most widely deployed Kademlia-based DHT. Useful for
  real-world design patterns. Note: Kadex uses its own message encoding, not
  BEP5's bencode — this is a design reference, not a wire-compat target.
- **Design rationale:** The guide links to GitHub issues/PRs for specific
  decisions (e.g. #23 for `:stale_after` tuning, #49 for probe measurements).
