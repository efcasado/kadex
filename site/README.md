# Kadex playground

![Live Kadex playground](docs/playground.png)

A live Kademlia playground. Real `Kadex` nodes run in the browser on Popcorn's
OTP/WebAssembly VM, and the page draws what they do:

- **The ring.** Nodes sit at their 160-bit identifiers. Messages travel between
  them as packets: lookups (`find_node`, `nodes`) in violet, liveness checks
  (`ping`, `pong`) in amber, with replies drawn hollow.
- **Routing tables.** Selecting a node splits the ring into its buckets, arcs
  that halve in size towards the node, and draws a chord to each contact. The
  inspector shows the same buckets as `k` slots that fill, go stale and get
  replaced live.
- **Live traffic.** Every few seconds a random node looks up a random
  identifier, so tables keep changing and a stopped node's contacts turn stale.
- **Message log.** Hover over a message to highlight both nodes and pair a
  request with its reply. A timeout marks the original request. Each manual
  or background lookup logs its query count and elapsed time.

## How it works

The playground subscribes to [Kadex telemetry](../guides/telemetry.md).
The handler forwards events to the network process, which sends the page
only events from the current nodes. Message sends animate packets. Routing
changes and completed lookups on the selected node refresh the inspector
from a `Kadex.routing_table/1` snapshot. Changes in last-seen order alone
appear on the next snapshot.

The playground transport delays each message by 160 to 580 ms. Nodes farther
apart on the ring take longer to reach each other. The animation uses the
same delay. The demo uses small settings for a ten-node network (`k: 4`,
`alpha: 2`, a request timeout above the slowest round trip and
`stale_after: 2`). IDs are deterministic only to keep the picture stable across
resets. Values (`put`, `get`, `delete`) aren't shown yet.

## Local development

Install [mise](https://mise.jdx.dev/), then run:

```sh
mise install
mise run setup
mise run dev
```

`mise run dev` builds the app and serves it with Wrangler at `http://127.0.0.1:8787`, including the cross-origin isolation headers required by `SharedArrayBuffer`.

Run all checks and create a production build with:

```sh
mise run check
```

After `wrangler login`, `mise run deploy` runs those checks and deploys the assets-only Worker configured in `wrangler.json`.

The Elixir app lives in `wasm/` and depends on the repository root through a path dependency. Its tests exercise real nodes natively; JavaScript tests cover the ring geometry and identifier helpers. Task environment limits keep Mix and Rebar within small CI containers, and setup prebuilds Brotli with two jobs because its Rebar hook otherwise uses an unbounded `make -j`.

Run the real-browser smoke test and regenerate the screenshot with:

```sh
npm run build
npx playwright install --with-deps chromium
npm run test:e2e
npm run capture
```

The browser test and Wrangler server use loopback only. `npm run capture` writes `docs/playground.png` after exercising join, inspect, lookup, and removal.
