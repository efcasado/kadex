# Kadex playground

![Live Kadex playground](docs/playground.png)

Real `Kadex` nodes run in the browser on Popcorn's OTP/WebAssembly VM.
The [mobile view](docs/playground-mobile.png) keeps the ring and recent
events together, just like the desktop view.

## Try it

1. Press **Put** to store `Madrid` under `city`. Diamonds mark keys on the
   same track as the nodes. Select a diamond or a row in **Keys** to see
   which nodes hold copies. Kadex chooses up to four nodes
   by XOR distance, so they can be far apart on the circle.
2. Pick **Get** from the arrow beside **Put**, then press **Get**. Each
   operation starts at a random live node. A node with a local copy can
   answer immediately, without sending a packet.
3. Use **Delete** and watch the rings turn dashed. These nodes now hold
   deletion markers (tombstones). Try **Get** again. A delete is best
   effort, so a former holder outside the closest four may still have a copy.

Values are immutable. Repeating a put with the same value renews it.
A different value or a tombstone blocks a write at that node until expiry.
Use another key or **Reset** to start with a fresh network. Keys and values
stay in the browser. Reloading clears the network.

## Explore the network

- **The ring.** Nodes sit at their 160-bit identifiers. Messages travel between
  them as packets: lookups (`find_node`, `nodes`) in violet, liveness checks
  (`ping`, `pong`) in amber and data messages in pink. Replies are hollow.
- **Routing tables.** Select a node to replace **Keys** with its inspector.
  Bucket arcs halve in size towards the node, and a chord connects it to each
  contact. Select the same node again, close the inspector or press Escape to
  return to **Keys**.
- **Key placement.** Nearby diamonds shift slightly along the track to keep
  symbols distinct. If a cluster is too crowded, select a key in **Keys** to
  give it priority. The stored identifiers and routing decisions stay the same.
- **Live traffic.** Every few seconds a random node looks up a random
  identifier, so tables keep changing and a stopped node's contacts turn stale.
- **Events.** The six most recent events appear below the ring, newest first.
  Hover over a message to highlight its nodes and pair it with its reply.
  A timeout brings the request back to the top or adds a notice if the
  original request has already left the feed.

## How it works

The playground subscribes to [Kadex telemetry](../guides/telemetry.md).
The handler forwards events to the network process, which sends the page
only events from the current nodes. Message sends animate packets. Routing
changes and completed lookups on the selected node refresh the inspector
from a `Kadex.routing_table/1` snapshot. Changes in last-seen order alone
appear on the next snapshot.

The playground takes the first 160 bits of the SHA-256 digest of a key's
UTF-8 text. It passes that identifier to `Kadex.put/4`, `Kadex.get/3` or
`Kadex.delete/3`. Its `Kadex.Store` backend delegates to `Kadex.Store.Map`
and reports entry changes through a site-local telemetry event. The ring
therefore includes local writes, evictions and tombstones. The event never
contains the stored value.

The playground transport delays each message by 160 to 580 ms. Nodes farther
apart on the ring take longer to reach each other. The animation uses the
same delay. The demo uses small settings for a ten-node network (`k: 4`,
`alpha: 2`, a request timeout above the slowest round trip and
`stale_after: 2`). IDs are deterministic only to keep the picture stable across
resets.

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

The browser test and Wrangler server use loopback only. `npm run capture`
writes `docs/playground.png` and `docs/playground-mobile.png` after storing
two keys.
