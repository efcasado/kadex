# Kadex playground

The playground is a static page that runs a Kadex network in the browser. The
nodes are the library itself, compiled from this repository and run with
[Popcorn](https://github.com/software-mansion/popcorn), which brings the Erlang
VM to WebAssembly. There is no server and no simulated protocol: the page draws
what the nodes report.

![The playground, with a key in the center of the ring and its messages beside it](docs/playground.png)

This document covers how the playground is built and how to work on it. For the
protocol, see [How Kadex works](../guides/how-kadex-works.md).

## Architecture

```mermaid
flowchart LR
  subgraph browser[Browser page]
    views[ring.js, events.js, store.js, toasts.js] <--> main[main.js]
  end
  subgraph vm[Erlang VM on WebAssembly]
    network[KadexSite.Network]
    nodes[Kadex nodes]
    network -- starts, stops, calls --> nodes
    nodes -- telemetry, bootstrap --> network
    nodes -- KadexSite.Transport --> nodes
  end
  main -- commands --> network
  network -- events --> main
```

### Elixir application

`wasm/` is a Mix project that depends on the library through a path dependency.

| Module | Role |
| --- | --- |
| `KadexSite.Application` | Starts the supervisors and attaches the telemetry handler |
| `KadexSite.Network` | Owns the cluster. Handles every command from the page and sends events back |
| `KadexSite.Events` | Turns telemetry events into the maps the page receives |
| `KadexSite.Transport` | A `Kadex.Transport` that delivers messages between processes after a fixed delay |
| `KadexSite.Store` | A `Kadex.Store` that wraps `Kadex.Store.Map` and reports every change to an entry |

### Page

The page is vanilla JavaScript, SVG and CSS, with no framework.

| File | Role |
| --- | --- |
| `src/main.js` | Boots the VM, holds the page state, sends commands and dispatches events |
| `src/ring.js` | Draws the nodes, buckets and packets |
| `src/events.js` | The message table |
| `src/toasts.js` | The outcome of what the user does, in the corner of the page |
| `src/messages.js` | Matches replies to requests and decides which messages a filter shows |
| `src/store.js` | The store operations of the selected node, and which nodes hold each key |
| `src/pages.js` | Enables cross-origin isolation on GitHub Pages |
| `src/dom.js` | A helper that creates elements |
| `src/style.css` | Imports the stylesheets in `src/styles/`. Design tokens are in `base.css` |

### Commands and events

The page calls the `kadex_network` process with a list, such as
`["put", 1, "city", "Madrid", 86400]`, where `1` is the number of the node that
runs the operation. It uses `reset`, `add_node`, `remove_node`,
`inspect`, `put`, `get` and `delete`. The tests also use `snapshot`. TTLs are in
seconds, and `Kadex.ID.from_key/1` turns the name into a key.

Each command returns a map with `ok: true` and its result, or `ok: false` and an
`error`. A missing key or a conflicting write is a result, not an error. Only
`reset` blocks the page. Store operations run in their own tasks, so other
commands can follow before they end.

What happens in the cluster reaches the page as events:

| Event | Sent when | Source |
| --- | --- | --- |
| `node` | A node starts, joins or stops, except on `reset` | `KadexSite.Network` |
| `operation` | A put, get or delete starts | `KadexSite.Network` |
| `message` | A node sends a request or a reply | `[:kadex, :message, :sent]` |
| `timeout` | A request gets no reply | `[:kadex, :request, :timeout]` |
| `routing` | A routing table changes | `[:kadex, :routing_table, :changed]` |
| `lookup` | A lookup ends | `[:kadex, :lookup, :stop]` |
| `entry` | A node stores, replaces or removes an entry | `[:kadex_site, :entry]` |

A request's `context` says why it was sent: `join`, `refresh`, `probe`, `put`,
`get`, `delete` or `repair`. A reply has none, so the page finds its request by ID.

`routing` and `lookup` only say that something changed. If they come from the
selected node, the page calls `inspect`, which reads `Kadex.routing_table/1`. The
library's events are documented in the [telemetry guide](../guides/telemetry.md).

### Design decisions

- **Copies on the ring come from the stores, not from messages.** A node can
  store its own copy without sending anything, and an accepted write can lose
  its reply. `KadexSite.Store` reports the entries themselves, without their
  values.
- **One process talks to the page.** Telemetry handlers run in the process that
  emits the event, so they only forward it. `KadexSite.Network` formats it, and
  drops events from nodes that are no longer in the cluster.
- **The cluster starts empty.** Every node comes from the **+** in the header, so
  each join can be followed on its own. **Reset** empties the cluster again.
- **Nodes join on their own.** Each node's `:bootstrap` option asks
  `KadexSite.Network` for a node to join through, a random one that has joined.
  All but the first count as joined once that run ends and they know a live node.
  Until then they start no store operations.
- **Stopping a node simulates a crash.** Nodes are killed, so they hand nothing
  over, and they are never restarted.
- **Node IDs are deterministic.** They spread nodes around the ring and keep the
  picture the same after each reset.
- **Latency is uniform.** Every message takes the selected delay, whatever the
  distance between the nodes. Request timeouts grow with it.

### Differences from the library's defaults

The playground uses short intervals, small buckets and few copies, so that
maintenance and full buckets are visible in a small network:

| Option | Playground | Library |
| --- | --- | --- |
| `:k` | 4 | 20 |
| `:replication_factor` | 3 | `:k` (20) |
| `:alpha` | 2 | 3 |
| `:stale_after` | 2 | 5 |
| `:refresh_interval` | 1 minute | 1 hour |
| `:replication_interval` | 15 seconds | off |
| `:expire_interval` | 1 second | 1 minute |
| `:bootstrap_interval` | 2 seconds | 30 seconds |
| `:request_timeout` | Twice the latency plus 300 ms, 0.8 seconds by default | 1 second |

**Settings** changes the number of copies, `:stale_after`, the refresh and
replication intervals, `:k` and the latency. The cluster is limited to 32 nodes.

### Cross-origin isolation

Popcorn needs `SharedArrayBuffer`, which browsers only allow on pages served
with isolation headers. GitHub Pages can't set them, so on the first visit the
page registers a [service worker](public/isolation.js) that adds them, then
reloads once. The worker caches nothing. The browser must allow service workers
and session storage for the site.

## Development

Install [mise](https://mise.jdx.dev/), then run these from `site/`:

| Command | Description |
| --- | --- |
| `mise install` | Installs the tools |
| `mise run dev` | Builds the playground and serves it at <http://127.0.0.1:5173/kadex/> |
| `mise run test` | Checks formatting, compiles and runs the unit tests |
| `mise run check` | Does the same, then builds |
| `mise run test:e2e` | Builds, installs the test browsers and runs the browser tests |
| `npm run capture` | Regenerates the screenshots in `docs/`. Needs a current build and the test browsers |

There is no hot reload. The local server serves the build without isolation
headers, as GitHub Pages does. After an edit, run `npm run build` in a second
terminal and reload the page.

### Common changes

- **A cluster setting** needs a control in `index.html`, an entry in `settings`
  in `main.js`, and support in `KadexSite.Network`: the `reset` command and its
  guard, the node options and the snapshot. `reset` takes the values by position,
  in the order of `settings`, and so does `configure/1` in the Elixir tests.
- **A setting's default** is the option selected in `index.html`. The page sends
  every setting when it starts, so the defaults in `KadexSite.Network` don't
  affect it. Keep them equal.
- **A telemetry event** needs a subscription in `KadexSite.Application`, a
  clause in `KadexSite.Events` and a case in `handleProtocolEvent` in `main.js`.
  Lookup, join and ping events don't come from the node's own process, so they
  also need a clause in `emitted?/4` in `KadexSite.Network`, which lookups have.
  Without one, the event is dropped silently.
- **A change to the page's appearance or interactions** needs new screenshots.
  Include desktop and mobile ones in the pull request.

A change to the library's public API, telemetry or store behaviour can break the
playground too, so CI also checks it when `lib/` changes.

### Tests

| Suite | Location | Covers |
| --- | --- | --- |
| Elixir | `wasm/test/` | The cluster, commands and events, with Kadex nodes on a regular Erlang VM |
| JavaScript | `tests/*.test.js` | Layout, filtering and text, without a browser |
| Browser | `tests/e2e/` | The built page. Chromium runs every test, Firefox and WebKit only the startup ones |

Browser tests boot with a latency of 50 ms, because joins and operations take five
times as long at the default of 250 ms. Pass other settings to `boot` instead of
resetting the cluster, and skip long timers with Playwright's clock instead of
waiting for them.

To run one browser test file against the current build, with the browsers installed:

```sh
npx playwright test tests/e2e/store.spec.js
```

See [CONTRIBUTING.md](../CONTRIBUTING.md) for the project's conventions.

## Deployment

The [Site workflow](../.github/workflows/site.yml) checks every pull request that
affects the playground. On `main`, it deploys the build it tested to
[GitHub Pages](https://efcasado.github.io/kadex/). The repository's Pages source
must be set to **GitHub Actions**.
