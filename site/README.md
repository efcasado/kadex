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

The Vite server listens on `127.0.0.1` and the Popcorn plugin supplies the cross-origin isolation headers required by `SharedArrayBuffer`.

Run all checks and create a production build with:

```sh
mise run check
```

The Elixir app lives in `wasm/` and depends on the repository root through a path dependency. Its tests exercise real nodes natively; JavaScript tests cover the ring geometry and identifier helpers. Task environment limits keep Mix and Rebar within small CI containers, and setup prebuilds Brotli with two jobs because its Rebar hook otherwise uses an unbounded `make -j`.

Run the real-browser smoke test and regenerate the screenshot with:

```sh
npm run build
npx playwright install --with-deps chromium
npm run test:e2e
npm run capture
```

The browser test and preview server use loopback only. `npm run capture` writes `docs/playground.png` after exercising join, inspect, lookup, and removal.

## Cloudflare Pages

Use these project settings:

| Setting | Value |
| --- | --- |
| Root directory | `site` |
| Build system | Version 3 (latest) |
| Build command | `bash cloudflare-build.sh` |
| Build output directory | `dist` |

Cloudflare Pages does not provide the required OTP 29 toolchain. The build script installs mise, uses the exact Elixir/OTP versions in `mise.toml`, fetches both JavaScript and Mix dependencies, and runs the Vite production build.

`public/_headers` is copied into the output and supplies the COOP/COEP headers, CSP, and cache policy. Keep these headers in production; without cross-origin isolation the VM cannot start. Serve the generated layout unchanged so Popcorn's workers and hashed runtime assets retain their paths.
