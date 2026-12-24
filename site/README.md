# Kadex playground

![Live Kadex playground](docs/playground.png)

The [playground](https://efcasado.github.io/kadex/) runs real `Kadex` nodes
in the browser on Popcorn's OTP/WebAssembly VM.
On desktop, the messages sit beside the ring. The
[mobile view](docs/playground-mobile.png) keeps them just below it.

## Try it

1. Press **Put** to store `Madrid` under `city`. The key moves to the center
   as a pink diamond, with the closest nodes on the inner rings. A pink outline
   marks each node holding a copy of `city`. The badge counts all live keys on that node.
   By default the playground targets up to three nodes by XOR distance, so they can be
   far apart once you press **Back** to return to the ring.
2. Pick **Get** from the arrow beside **Put**, then press **Get**. The
   random node that starts the operation pulses. The value appears in
   **Messages**. The outlines show every holder, even when a node answers
   from its local store without sending a packet.
3. Use **Delete** and watch the rings turn dashed. These nodes now hold
   deletion markers (tombstones). Try **Get** again. A delete is best
   effort, so a former holder outside the current replica set may still have a copy.

Values are immutable. Repeating a put with the same value renews it.
A different value or a tombstone blocks a write at that node until expiry.
Use another key, or **Reset** under **Settings** to start with a fresh network. Keys and values
stay in the browser. Reloading clears the network.

## Change the cluster

Press **Settings**, or the sliders button on phones, to choose **K**,
**Replicas**, **Refresh**, **Repair**, **Stale after** and **Latency** in the
[settings popover](docs/playground-settings.png). It also holds **Reset**.
Click outside it or press Escape to close it without losing your edits.
Changes stay pending until you press **Reset**, which clears the data and
starts five nodes with the selected settings. Nodes added later inherit
them too.

**Add node** starts a node that joins in the background, through the
`:bootstrap` option. A dotted node border marks a join in progress. If the
node it joins through stops first, the attempt times out and it tries
another about two seconds later. You can add more nodes, select or stop
them, reset the cluster or run a store operation while nodes join. The
playground chooses a random node that has finished joining to start each
store operation.
**Stop node** stops a random node that has finished joining, whether or not
it holds a key. To choose the node yourself, select it first.
Stopped nodes leave without telling the others and stay on the ring as red
dashed outlines for 25 seconds, or longer if the selected node lists them. You can stop them all, then add nodes to
start again.
The playground supports up to 32 nodes, including joins in progress.
See the full ring on [desktop](docs/playground-32-desktop.png) and
[mobile](docs/playground-32-mobile.png).

- **K** sets the routing bucket capacity and lookup width. It ranges from
  1 to 20 and defaults to 20.
- **Replicas** sets the target number of copies, including the first. The
  playground defaults to 3. Choose 1 through K, even with fewer nodes.
  Lowering K below Replicas lowers both pending settings. Raising K leaves
  Replicas unchanged. The result of a write counts the nodes that
  acknowledged it, while the ring shows which nodes hold a copy.
- **Refresh** sets how long a bucket can go without a lookup before it is
  due for a refresh. Choose 15 seconds to one hour, or **Off** to disable
  automatic bucket refreshes. The playground defaults to 30 seconds. Four
  times per interval, nodes also ping the least recently seen contact in each
  full bucket that has another node waiting, so **Off** stops these pings too.
- **Repair** sets how often each node sends the entries it holds to the
  closest nodes, replacing copies lost when nodes stop. When closer nodes
  have joined and all hold the value, a former holder drops its copy. Choose
  15 seconds to five minutes, or **Off** to disable repairs. The playground
  defaults to 15 seconds, the library to off. A repair never extends a TTL.
- **Stale after** sets how many requests in a row a contact must fail before
  the node stops using it. The playground defaults to 2, the library to 5.
  Select a node to see its stale contacts in red.
  Lookups then ping it instead of waiting for it, in case it comes back.
- **Latency** sets a fixed one-way delay for every message. Choose **Off**,
  **50ms**, **100ms**, **250ms**, **500ms** (default), **1s** or **2s**. At
  500 ms, a ping and its reply take about a second in total. At **2s**, a
  join in a large ring finds only some of the nodes, because Kadex ends each
  of its own lookups after ten seconds. With **Off**, nodes send messages
  immediately and flash on the ring.

To watch a repair, press **Put**, then stop one of the nodes holding the
key. Within about 15 seconds messages with the `repair` context appear and
another node takes the missing copy. Then add nodes: when one joins closer
to the key, a copy moves to it.

## Choose a TTL

**Put** and **Delete** each have a **TTL** beside them, from 5 seconds to
24 hours (default). It applies to that operation alone, so it needs no **Reset**.

- For **Put**, it is how long the value lives.
- For **Delete**, it is how long the key stays blocked. An older copy can
  return after a short one.

The countdown starts before lookup, so latency consumes part of the
lifetime. If the deadline passes before any node accepts a write, the
operation fails. Nodes sweep expired entries every second.

Set **TTL 5s** and press **Put**. Watch the outlines disappear as the copies
expire. **Get** will then report a miss.

## Explore the network

- **Node IDs.** The ring shows the first two hexadecimal digits of each
  node's 160-bit ID. Messages and the line below the ring show four. Prefixes extend
  when needed to distinguish nodes.
- **The ring.** Each node sits at its ID's position on the ring. Packets
  and messages have one color per request: `ping` is amber, `find_node`
  violet, `find_value` cyan, `store` green and `delete` fuchsia. A reply has
  the color of its request and a hollow dot. Pink marks copies.
- **[Select a node](docs/playground-selected.png).** Click or tap a node to
  move it to the center, with every other node around it by XOR distance.
  Each ring is one bucket: the outer ring covers the far half of the ID
  space, and each ring inwards half as much. Buckets 5 and up share the
  inner ring. Nodes are evenly spaced on a ring, so their place along it says
  nothing about which one is closer.
  - Contacts have a solid outline, and nodes waiting for a free slot a dashed
    one. Stale and stopped contacts are red. Faded nodes are ones it has no
    contact for, whether or not they have stopped.
  - Hover over a ring to highlight its contacts and see how full the bucket
    is. Tapping it or pressing Enter highlights it for two seconds.
  - The line below names up to two keys the node holds and counts the rest.
    **Copy ID** copies all 40 digits of its ID. If the browser blocks copying, the full ID appears in
    **Messages** instead.
  - **Stop node** stops the selected node, and names it.
  - Select the same node again, press **Back** or Escape, or click the empty
    canvas to return to the ring.
- **Follow a key.** A store operation moves its key to the center in the same
  way, so lookups close in on the nodes that hold it.
- **Maintenance.** After joins finish, the only traffic comes from Kadex
  maintenance and your store operations. A quiet ring is normal. Nodes check
  for idle buckets every quarter of the refresh interval and refresh them
  with `find_node`. To see probes, choose **K 2** and **Refresh 15s**, press
  **Reset** and add nodes until a selected node has one waiting. Then stop a
  contact in that bucket: once enough pings fail, the waiting node takes its
  slot.
- **Messages.** The table shows up to 200 rows, newest first, with one
  row per request or reply. **Source** sent it and **Target** receives it.
  **Latency** is the one-way delay, or `timeout` when a request got no reply.
  Only tablets have room for the detail column. Elsewhere, hover over a row
  to see details such as the ID a request looks for. Phones also hide the time.
  - **Context** tells why a request was sent: `join`, `refresh`, `probe`,
    `put`, `get`, `delete` or `repair`, with the key where there is one. A
    reply has the context of its request.
  - With a node in the center, the ring and the table only show the messages it
    sends or receives. With a key in the center, they only show the messages
    about that key.
  - Click a kind of message in the legend, such as `ping`, to show only that
    kind and its replies. Click it again to show them all.
  - The page remembers the last 2,000 rows, so a filter can bring back older
    ones.
  - Shaded rows aren't messages. They show the result of your store operations,
    and the nodes that started, joined or stopped. Filters always keep the
    results, but hide the node changes unless they are about the node in the
    center. A node keeps its own copy without sending a message, so a put on 3
    nodes can show two `store` rows.
  - Hover, tap or use the keyboard on a row to highlight both nodes and the
    matching request or reply.

## How it works

The playground subscribes to [Kadex telemetry](../guides/telemetry.md).
The handler forwards events to the network process, which sends the page
only events from the current nodes. Message sends animate packets and carry
the kind and reason behind each context. The page matches replies by request
ID. Routing changes and completed lookups on the selected node refresh the
ring from a `Kadex.routing_table/1` snapshot. Changes in last-seen order
alone appear on the next snapshot.

The playground calls `Kadex.ID.from_key/1` on the key's UTF-8 text.
It passes that identifier to `Kadex.put/4`, `Kadex.get/3` or
`Kadex.delete/3`. Its `Kadex.Store` backend delegates to `Kadex.Store.Map`
and reports entry changes through a site-local telemetry event. The ring
therefore includes local writes, evictions and tombstones. The event never
contains the stored value.

Packets travel for the selected latency regardless of distance on the ring.
The demo uses `alpha: 2`. Each request gets a round trip
plus 300 ms before timing out. Longer operations also get more time at high
latencies. To use the library's default refresh, choose **Refresh 1h**
(`refresh_interval`).
IDs are deterministic to keep the picture stable across resets.

## Local development

The interface uses vanilla JavaScript, SVG and CSS. The
[stylesheet entry point](src/style.css) imports the shared
[design tokens](src/styles/base.css), component styles, motion and
responsive rules. Vite bundles these into one stylesheet.

Install [mise](https://mise.jdx.dev/). From `site/`, run

```sh
mise install
mise run dev
```

Open [the local playground](http://127.0.0.1:5173/kadex/). The development
task installs dependencies, builds the site and serves it on loopback with
Vite's preview server. After editing a file, run `npm run build` in
a second terminal and reload the page.

## Testing

Run `mise run check` to install dependencies, check formatting, compile
with warnings as errors, run the JavaScript and Elixir tests and build
`dist/kadex/`. The Elixir app in `wasm/` depends on the repository root
through a path dependency. Its tests exercise real nodes natively.

To test that build in browsers, run

```sh
mise run test:e2e
```

This installs Playwright browsers and runs the end-to-end suite against
the built site, serving the same static files as GitHub Pages on loopback.
Tests run in parallel across workers. Chromium, Firefox and WebKit cover
startup, store operations, return visits and failure recovery. Chromium
also exercises the desktop and mobile controls, routing, maintenance and
cluster settings across these spec files:

- `boot.spec.js` — service worker, cross-origin isolation, recovery
- `layout.spec.js` — default layout, responsive viewports, full ring
- `selection.spec.js` — selected node, buckets, copy ID, keyboard navigation
- `store.spec.js` — put/get/delete, copies, tombstones, TTL, reset
- `messages.spec.js` — message table, contexts, filters, scrolling
- `settings.spec.js` — cluster settings, pending changes, popover
- `cluster.spec.js` — add/remove/stop nodes, joins, repair, ring cap
- `mobile.spec.js` — touch and phone interactions

Run `npm run capture` to regenerate the screenshots in `docs/` with Chromium.

## GitHub Pages

The [Site workflow](../.github/workflows/site.yml) tests pull requests.
On a push to `main` that affects the playground, it publishes the tested
contents of `dist/kadex/` to [GitHub Pages](https://efcasado.github.io/kadex/).
The repository uses **GitHub Actions** as its Pages source.

Popcorn needs cross-origin isolation for `SharedArrayBuffer`. On the first
visit, the browser registers a [service worker](public/isolation.js) scoped
to `/kadex/` and reloads once. The worker adds isolation headers to the
playground document and worker scripts. It stores no assets or cluster data.
Browsers must allow service workers and session storage for this site.
