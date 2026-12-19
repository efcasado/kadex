# Kadex playground

![Live Kadex playground](docs/playground.png)

A minimal landing page and live Kademlia playground. The ring positions nodes by their real 160-bit identifiers, animates protocol messages, and opens a live routing-table inspector when a node is selected.

The browser runs actual `Kadex` nodes on Popcorn's OTP/WebAssembly VM. A site-local transport adds message tracing; joins, lookups, routing tables, timeouts, and contact eviction are handled by the library itself. IDs are deterministic only to keep the visualization stable across resets. Value storage is intentionally not part of this demo.

## Local development

Install [mise](https://mise.jdx.dev/), then run:

```sh
mise install
mise run setup
mise run dev
```

`mise run dev` builds the app and serves it with Wrangler at `http://127.0.0.1:8787`, including the cross-origin isolation headers required by `SharedArrayBuffer`. Use `mise run dev:vite` instead when you want Vite’s hot reload.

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

The browser test and preview server use loopback only. `npm run capture` writes `docs/playground.png` after exercising join, inspect, lookup, and removal.
