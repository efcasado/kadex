import { isReply, messageClass } from "./messages.js";

const SVG_NS = "http://www.w3.org/2000/svg";
export const ID_SPACE = 1n << 160n;

const CENTER = 320;
const NODE_RADIUS = 214;
// With an ID in the center, bucket 0 is the outer ring.
const OUTER_RING = 250;
const RING_STEP = 37;
const INNER_RING = 5;
// Between a bucket's number and the nodes beside it, with room for a key count.
const LABEL_SPACE = 48;
const TRAIL_LENGTH = 54;
const GHOST_MS = 25_000;
const MOVE_MS = 650;

export function normalizeId(id) {
  if (typeof id !== "string" || !/^[0-9a-fA-F]{40}$/.test(id)) {
    throw new Error("A Kadex ID must contain exactly 40 hexadecimal characters.");
  }

  return id.toLowerCase();
}

export function shortId(id, length = 8) {
  return normalizeId(id).slice(0, length);
}

export function idFraction(id) {
  const value = BigInt(`0x${normalizeId(id)}`);
  const scale = 1_000_000n;
  return Number((value * scale) / ID_SPACE) / Number(scale);
}

export function pointForId(id, centerX = CENTER, centerY = CENTER, radius = NODE_RADIUS) {
  return pointAt(idFraction(id), radius, centerX, centerY);
}

function pointAt(fraction, radius, centerX = CENTER, centerY = CENTER) {
  const angle = fraction * Math.PI * 2 - Math.PI / 2;
  return {
    x: centerX + Math.cos(angle) * radius,
    y: centerY + Math.sin(angle) * radius,
    angle,
  };
}

function angleFraction(point) {
  return (Math.atan2(point.y - CENTER, point.x - CENTER) + Math.PI / 2) / (Math.PI * 2);
}

// The number of leading bits two IDs share, which is also their bucket.
export function bucketIndex(a, b) {
  const distance = BigInt(`0x${normalizeId(a)}`) ^ BigInt(`0x${normalizeId(b)}`);
  return distance === 0n ? 160 : 160 - distance.toString(2).length;
}

// The few nodes closer than the inner ring share it.
export function ringOf(bucket) {
  return Math.min(bucket, INNER_RING);
}

export function ringRadius(ring) {
  return OUTER_RING - ring * RING_STEP;
}

// Put each ID on the ring of its bucket, evenly spaced and as near as that
// allows to where it sits on the full ring. Rings turn to keep the top free for
// the bucket's number, or to have it between two nodes if they are too close.
export function centeredLayout(center, ids) {
  const members = new Map();
  for (const id of [...ids].sort()) {
    const ring = ringOf(bucketIndex(center, id));
    members.set(ring, [...(members.get(ring) ?? []), id]);
  }

  const points = new Map();
  for (const [ring, inside] of members) {
    const count = inside.length;
    let offset = inside.reduce((sum, id, index) => sum + idFraction(id) - index / count, 0) / count;
    const space = Math.min(LABEL_SPACE / (2 * Math.PI * ringRadius(ring)), 0.5 / count);
    const nearest = offset - Math.round(offset * count) / count;
    if (Math.abs(nearest) < space) offset += (nearest < 0 ? -space : space) - nearest;
    inside.forEach((id, index) => points.set(id, { ring, ...pointAt(offset + index / count, ringRadius(ring)) }));
  }
  return { points, rings: Math.max(-1, ...members.keys()) + 1 };
}

// In identifier order, only the adjacent IDs can share the longest prefix.
export function nodePrefixes(nodes, minimum) {
  const sorted = [...nodes].sort((a, b) => a.id.localeCompare(b.id));
  const labels = new Map();
  sorted.forEach(({ key, id }, index) => {
    let length = minimum;
    for (const neighbor of [sorted[index - 1], sorted[index + 1]]) {
      if (!neighbor) continue;
      while (length < id.length && neighbor.id.startsWith(id.slice(0, length))) length++;
    }
    labels.set(key, shortId(id, length));
  });
  return labels;
}

export function curvePath(from, to, kind) {
  const dx = to.x - from.x;
  const dy = to.y - from.y;
  const distance = Math.hypot(dx, dy);

  if (distance === 0) {
    throw new Error("Cannot draw a message between identical points.");
  }

  const ux = dx / distance;
  const uy = dy / distance;
  const inset = Math.min(20, distance / 3);
  const start = { x: from.x + ux * inset, y: from.y + uy * inset };
  const end = { x: to.x - ux * inset, y: to.y - uy * inset };
  const bend = Math.min(70, distance * 0.2) * (isReply(kind) ? -1 : 1);
  const controlX = (start.x + end.x) / 2 - uy * bend;
  const controlY = (start.y + end.y) / 2 + ux * bend;

  return `M ${start.x} ${start.y} Q ${controlX} ${controlY} ${end.x} ${end.y}`;
}

function svg(name, attributes = {}, text = null) {
  const element = document.createElementNS(SVG_NS, name);

  for (const [key, value] of Object.entries(attributes)) {
    element.setAttribute(key, String(value));
  }

  if (text !== null) element.textContent = text;
  return element;
}

const ease = (t) => (t < 0.5 ? 2 * t * t : 1 - (-2 * t + 2) ** 2 / 2);
const between = (from, to, t) => ({ x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t });
const apart = (a, b) => Math.hypot(a.x - b.x, a.y - b.y);

export function createRing(container, { onSelect, onBand }) {
  container.innerHTML = `
    <svg class="topology" viewBox="0 0 640 640" role="group" aria-label="Kadex network">
      <defs>
        <radialGradient id="ring-glow">
          <stop offset="55%" stop-color="#7c6cf2" stop-opacity="0" />
          <stop offset="72%" stop-color="#7c6cf2" stop-opacity="0.07" />
          <stop offset="100%" stop-color="#7c6cf2" stop-opacity="0" />
        </radialGradient>
        <radialGradient id="center-fade">
          <stop offset="45%" stop-color="#0a0c14" stop-opacity="0.92" />
          <stop offset="100%" stop-color="#0a0c14" stop-opacity="0" />
        </radialGradient>
        <filter id="packet-glow" x="-200%" y="-200%" width="500%" height="500%">
          <feGaussianBlur stdDeviation="3" result="blur" />
          <feMerge><feMergeNode in="blur" /><feMergeNode in="SourceGraphic" /></feMerge>
        </filter>
      </defs>
      <circle cx="320" cy="320" r="300" fill="url(#ring-glow)" />
      <g class="at-rest" aria-hidden="true">
        <g class="ring-scale"></g>
        <circle class="ring-track" cx="320" cy="320" r="${NODE_RADIUS}" />
      </g>
      <g class="band-layer"></g>
      <g class="ring-center at-rest" aria-hidden="true">
        <circle cx="320" cy="320" r="92" fill="url(#center-fade)" />
        <text class="center-title" x="320" y="314" text-anchor="middle"></text>
        <text class="center-caption" x="320" y="348" text-anchor="middle"></text>
      </g>
      <g class="message-layer" aria-hidden="true"></g>
      <g class="node-layer"></g>
    </svg>
  `;

  const layer = (name) => container.querySelector(`.${name}`);
  const nodeLayer = layer("node-layer");
  const messageLayer = layer("message-layer");
  const bandLayer = layer("band-layer");
  const centerTitle = layer("center-title");
  const centerCaption = layer("center-caption");
  const reducedMotion = window.matchMedia("(prefers-reduced-motion: reduce)");
  const nodes = new Map();
  const bands = new Map();
  const packets = new Set();
  let selected = null;
  let selectedLabel;
  // The key in the center, as { id, group, point }.
  let keyMarker = null;
  let table = null;
  let highlighted = { keys: [], index: null };
  let movedAt = null;
  let plan = "";
  let frame = null;

  // SVG groups don't turn Enter and Space into clicks like buttons do.
  function clickOnKey(target) {
    target.addEventListener("keydown", (event) => {
      if (event.key !== "Enter" && event.key !== " ") return;
      event.preventDefault();
      target.dispatchEvent(new MouseEvent("click", { bubbles: true }));
    });
  }

  const scale = layer("ring-scale");
  scale.append(svg("circle", { class: "ring-outline", cx: CENTER, cy: CENTER, r: 272 }));
  for (let index = 0; index < 64; index += 1) {
    const major = index % 16 === 0;
    const inner = pointAt(index / 64, 268);
    const outer = pointAt(index / 64, 272);
    scale.append(
      svg("line", {
        x1: inner.x,
        y1: inner.y,
        x2: outer.x,
        y2: outer.y,
        class: major ? "ring-tick ring-tick-major" : "ring-tick",
      }),
    );
  }
  for (const [fraction, text] of [[0, "0x0"], [0.25, "0x4"], [0.5, "0x8"], [0.75, "0xc"]]) {
    const point = pointAt(fraction, 292);
    scale.append(svg("text", { class: "ring-scale-label", x: point.x, y: point.y + 4, "text-anchor": "middle" }, text));
  }

  function createNode(node) {
    const label = shortId(node.id, 2);
    const group = svg("g", {
      class: "node is-entering",
      role: "button",
      tabindex: "0",
      "data-key": node.key,
      "aria-label": `Select node ${label}, identifier ${node.id}`,
      "aria-pressed": "false",
    });
    const hit = svg("ellipse", { class: "node-hit", rx: 24, ry: 24 });
    const body = svg("g", { class: "node-body" });
    body.append(
      svg("circle", { class: "node-halo", r: 22 }),
      svg("circle", { class: "node-core", r: 15 }),
      svg("text", { class: "node-label", dy: "0.35em", "text-anchor": "middle" }, label),
    );
    const badge = svg("g", { class: "node-count", display: "none" });
    const count = svg("text", { "text-anchor": "middle", dy: "0.35em" });
    badge.append(svg("circle", { r: 10 }), count);
    const clock = svg("g", { class: "node-clock", transform: "translate(13 12)" });
    clock.append(svg("circle", { r: 6.5 }), svg("path", { d: "M0 -3.4V0.4H2.6" }));
    group.append(svg("title", {}, `Node ${label} · ${node.id}`), hit, body, clock, badge);
    group.addEventListener("click", () => onSelect(node.key));
    clickOnKey(group);
    group.addEventListener("animationend", () => group.classList.remove("is-entering"), { once: true });
    nodeLayer.append(group);
    return { key: node.key, id: node.id, label, home: pointForId(node.id), point: null, group, hit, badge, count, ghostTimer: null };
  }

  function retire(entry) {
    entry.group.classList.remove("is-joining");
    entry.group.classList.add("is-ghost");
    entry.group.removeAttribute("role");
    entry.group.removeAttribute("tabindex");
    entry.group.removeAttribute("aria-pressed");
    entry.group.setAttribute("aria-hidden", "true");
    entry.group.querySelector("title").textContent = `Node ${entry.label} · stopped`;
    entry.ghost = true;
    // Nodes keep pinging a stopped contact, so messages must not keep it here.
    entry.ghostTimer = window.setTimeout(() => {
      entry.expired = true;
      arrange();
    }, GHOST_MS);
  }

  // A stopped node stays while the selected node still lists it.
  function restoreGhosts() {
    for (const { key, id, online } of table?.contacts ?? []) {
      if (online || nodes.has(key)) continue;
      const entry = createNode({ key, id });
      nodes.set(key, entry);
      retire(entry);
      window.clearTimeout(entry.ghostTimer);
      entry.expired = true;
    }
  }

  // At rest, a new node can also take the place of a stopped one.
  function sweepGhosts(centered) {
    const live = [...nodes.values()].filter((entry) => !entry.ghost);
    const listed = new Set(table?.contacts.map((contact) => contact.key));
    for (const entry of nodes.values()) {
      if (!entry.ghost || listed.has(entry.key)) continue;
      if (!entry.expired && (centered || !live.some(({ home }) => apart(home, entry.home) < 35))) continue;
      window.clearTimeout(entry.ghostTimer);
      entry.group.remove();
      nodes.delete(entry.key);
    }
  }

  // A new node can share its first digits with the stopped one it replaces.
  function relabel() {
    const labels = nodePrefixes([...nodes.values()], 2);
    for (const entry of nodes.values()) {
      // The center has room for the label that the rest of the page uses.
      entry.label = entry.key === selected ? selectedLabel : labels.get(entry.key);
      entry.group.querySelector(".node-label").textContent = entry.label;
      if (entry.ghost) entry.group.querySelector("title").textContent = `Node ${entry.label} · stopped`;
    }
  }

  function centerId() {
    return nodes.get(selected)?.id ?? keyMarker?.id ?? null;
  }

  // Find where everything belongs, then move it there.
  function arrange() {
    const center = centerId();
    sweepGhosts(center !== null);
    relabel();
    const entries = [...nodes.values()];
    const others = entries.filter((entry) => entry.id !== center);
    const layout = center && centeredLayout(center, others.map(({ id }) => id));
    container.classList.toggle("is-centered", center !== null);
    drawBands(center, layout);

    const middle = { x: CENTER, y: CENTER };
    for (const entry of entries) {
      const target = !layout ? entry.home : entry.id === center ? middle : layout.points.get(entry.id);
      entry.ring = layout ? target.ring : undefined;
      entry.target = { x: target.x, y: target.y };
    }
    if (keyMarker) keyMarker.target = middle;
    drawStates();

    const items = movable();
    for (const item of items) if (!item.point) place(item, item.target);
    const next = items.map(({ target }) => `${target.x.toFixed(1)},${target.y.toFixed(1)}`).join();
    // A refresh in the middle of a move must not restart it.
    if (movedAt !== null && next === plan && items.every((item) => item.from)) return;
    plan = next;
    for (const item of items) item.from = item.point;
    movedAt = null;
    if (!items.some((item) => apart(item.point, item.target) > 0.1)) return;
    if (reducedMotion.matches) {
      for (const item of items) place(item, item.target);
      redrawPackets();
    } else {
      movedAt = performance.now();
      requestTick();
    }
  }

  function movable() {
    return keyMarker ? [...nodes.values(), keyMarker] : [...nodes.values()];
  }

  function place(item, point) {
    item.point = point;
    item.group.setAttribute("transform", `translate(${point.x} ${point.y})`);
    // Neighbors sit beside a node at rest, and on the next ring otherwise.
    const turn = centerId() === null ? 0.25 : 0;
    item.hit?.setAttribute("transform", `rotate(${(angleFraction(point) - turn) * 360})`);
  }

  function render(snapshot) {
    const live = new Set(snapshot.nodes.map((node) => node.key));

    for (const node of snapshot.nodes) {
      if (!nodes.has(node.key)) nodes.set(node.key, createNode(node));
      nodes.get(node.key).group.classList.toggle("is-joining", node.joining);
    }
    for (const entry of nodes.values()) {
      if (!entry.ghost && !live.has(entry.key)) retire(entry);
    }

    const homes = snapshot.nodes.map((node) => nodes.get(node.key).home);
    // Nodes are in identifier order, including the pair across the zero mark.
    const dense = homes.length > 1 && homes.some((point, i) => apart(point, homes[(i + 1) % homes.length]) < 66);
    container.classList.toggle("is-dense", dense);
    arrange();
  }

  function clear() {
    for (const entry of nodes.values()) window.clearTimeout(entry.ghostTimer);
    nodes.clear();
    nodeLayer.replaceChildren();
    keyMarker = null;
    clearMessages();
    setBuckets(null);
  }

  function setCenter(title, caption) {
    centerTitle.textContent = title;
    // A key with copies and tombstones can outgrow the ring on one line.
    const lines = caption.length > 26 ? caption.split(/ · (?!.* · )/) : [caption];
    centerCaption.replaceChildren(
      ...lines.map((line, index) => svg("tspan", { x: CENTER, dy: index ? "1.6em" : 0 }, line)),
    );
  }

  // Move a node or a key to the center, or everything back to the ring.
  function setFocus(node, label, keyId) {
    selected = node;
    selectedLabel = label;
    for (const entry of nodes.values()) {
      const isSelected = entry.key === node;
      entry.group.classList.toggle("is-selected", isSelected);
      if (!entry.ghost) entry.group.setAttribute("aria-pressed", String(isSelected));
    }

    const wanted = node === null ? keyId : null;
    if ((keyMarker?.id ?? null) !== wanted) {
      keyMarker?.group.remove();
      keyMarker = null;
      if (wanted) {
        const group = svg("g", { class: "key-marker", "aria-hidden": "true" });
        group.append(svg("path", { d: "M 0 -17 L 17 0 L 0 17 L -17 0 Z" }));
        nodeLayer.append(group);
        keyMarker = { id: wanted, group, point: null };
        place(keyMarker, pointForId(wanted));
      }
    }
    arrange();
  }

  function createBand(index) {
    const band = svg("g", { class: "band", "data-index": index });
    band.style.setProperty("--bucket", `var(--bucket-${index})`);
    band.append(
      svg("circle", { class: "band-hit", cx: CENTER, cy: CENTER, r: ringRadius(index) }),
      svg("circle", { class: "band-arc", cx: CENTER, cy: CENTER, r: ringRadius(index) }),
    );
    if (selected !== null) {
      band.setAttribute("role", "button");
      band.setAttribute("tabindex", "0");
      const { x, y } = pointAt(0, ringRadius(index));
      band.append(svg("text", { class: "band-label", x, y, "text-anchor": "middle", dy: "0.35em" }, `#${index}`));
      clickOnKey(band);
      onBand(band, index);
    }
    bandLayer.append(band);
    return band;
  }

  // Rings outlive a refresh, so they keep the pointer and keyboard focus.
  function drawBands(center, layout) {
    if (bandLayer.dataset.center !== String(center)) {
      bandLayer.dataset.center = center;
      bandLayer.replaceChildren();
      bands.clear();
    }
    const count = layout?.rings ?? 0;
    for (const [index, band] of bands) {
      if (index < count) continue;
      band.remove();
      bands.delete(index);
    }
    // A ring that goes away under the pointer sends no event.
    if (highlighted.index !== null && highlighted.index >= count) highlight();
    for (let index = 0; index < count; index += 1) {
      if (!bands.has(index)) bands.set(index, createBand(index));
      const band = bands.get(index);
      if (selected === null) continue;
      const inside = table?.buckets.filter((bucket) => ringOf(bucket.index) === index) ?? [];
      band.classList.toggle("is-filled", inside.some((bucket) => bucket.contacts.length > 0));
      band.setAttribute("aria-label", inside.map(({ description }) => description).join(". ") || `Bucket ${index}: empty`);
    }
  }

  // Until its routing table arrives, a selected node seems to know everyone.
  function drawStates() {
    const contacts = new Map(table?.contacts.map((contact) => [contact.key, contact]));
    for (const entry of nodes.values()) {
      const contact = contacts.get(entry.key);
      const inTable = table !== null && entry.key !== selected;
      const states = {
        "is-contact": contact && !contact.waiting,
        "is-waiting": contact?.waiting,
        "is-stale": contact?.stale && !entry.ghost,
        "is-unknown": inTable && !contact,
      };
      for (const [name, on] of Object.entries(states)) entry.group.classList.toggle(name, Boolean(on));
      if (contact) entry.group.style.setProperty("--bucket", `var(--bucket-${ringOf(contact.bucket)})`);
      else entry.group.style.removeProperty("--bucket");
      if (states["is-waiting"]) entry.place = `waiting for a slot in bucket ${contact.bucket}`;
      else if (states["is-unknown"]) entry.place = `not a contact of ${nodes.get(selected)?.label ?? "the selected node"}`;
      else entry.place = "";
      describe(entry);
    }
  }

  function describe(entry) {
    if (entry.ghost) return;
    const { label, id, names = [], holds, place } = entry;
    const joining = entry.group.classList.contains("is-joining") && "joining";
    const count = `${names.length} ${names.length === 1 ? "key" : "keys"}`;
    const status = holds === "value" ? "holds selected key" : holds === "tombstone" && "deletion marker";
    entry.group.querySelector("title").textContent =
      [`Node ${label}`, joining, place, id, names.join(", ")].filter(Boolean).join(" · ");
    entry.group.setAttribute("aria-label", [`Select node ${label}`, joining, place, count, status].filter(Boolean).join(", "));
  }

  // Pass the selected node's buckets, or null without a routing table.
  function setBuckets(buckets) {
    table = buckets && {
      buckets,
      contacts: buckets.flatMap((bucket) => [
        ...bucket.contacts.map((contact) => ({ ...contact, bucket: bucket.index, waiting: false })),
        ...bucket.replacements.map((contact) => ({ ...contact, bucket: bucket.index, waiting: true })),
      ]),
    };
    restoreGhosts();
    arrange();
    highlight(highlighted);
  }

  function highlight({ keys = [], index = null } = {}) {
    highlighted = { keys, index };
    container.classList.toggle("is-focusing", index !== null);
    for (const [ring, band] of bands) band.classList.toggle("is-hot", ring === index);
    for (const entry of nodes.values()) {
      const inBucket = index !== null && entry.ring === index && !entry.group.classList.contains("is-unknown");
      entry.group.classList.toggle("is-hot", keys.includes(entry.key) || inBucket);
    }
  }

  function setData(active, liveKeys) {
    for (const entry of nodes.values()) {
      const kind = !entry.ghost && selected === null && active?.holders.get(entry.key);
      entry.group.classList.toggle("has-copy", kind === "value");
      entry.group.classList.toggle("has-tombstone", kind === "tombstone");
      const names = liveKeys.get(entry.key);
      if (entry.ghost || !names) {
        entry.badge.setAttribute("display", "none");
      } else {
        // Rings leave no room outside a node, so the badge sits on its corner.
        const corner = entry.key === selected ? 20 : 15;
        const x = centerId() ? corner : (entry.home.x - CENTER) * 27 / NODE_RADIUS;
        const y = centerId() ? -corner : (entry.home.y - CENTER) * 27 / NODE_RADIUS;
        entry.badge.setAttribute("transform", `translate(${x} ${y})`);
        entry.count.textContent = names.length > 99 ? "99+" : String(names.length);
        entry.badge.removeAttribute("display");
      }
      entry.names = names;
      entry.holds = kind;
      describe(entry);
    }
  }

  // Local reads may finish without sending a single packet.
  function showOperation(key) {
    const source = nodes.get(key);
    if (source && !source.ghost && !reducedMotion.matches) ripple(source, "kind-data");
  }

  function flash(entry, className) {
    const body = entry.group.querySelector(".node-body");
    body.classList.remove(className);
    void body.getBoundingClientRect();
    body.classList.add(className);
  }

  function ripple(entry, kindClass) {
    const circle = svg("circle", { class: `ripple ${kindClass}`, r: 16 });
    entry.group.insertBefore(circle, entry.group.querySelector(".node-body"));
    circle.addEventListener("animationend", () => circle.remove(), { once: true });
  }

  function showMessage(event) {
    const from = nodes.get(event.from);
    const to = nodes.get(event.to);
    if (!from || !to || from === to) return;

    const kindClass = messageClass(event);
    from.group.querySelector(".node-core").setAttribute("class", `node-core ${kindClass}`);
    flash(from, "is-sending");

    const duration = event.latency;
    if (duration === 0) {
      if (!to.ghost) flash(to, "is-receiving");
      return;
    }

    if (reducedMotion.matches) {
      window.setTimeout(() => flash(to, "is-receiving"), duration);
      return;
    }

    const group = svg("g", { class: `packet ${kindClass}${to.ghost ? " is-lost" : ""}` });
    const wire = svg("path", { class: "packet-wire" });
    const trail = svg("path", { class: "packet-trail" });
    const head = svg("circle", { class: "packet-head", r: 3.6, filter: "url(#packet-glow)" });
    group.append(wire, trail, head);
    messageLayer.append(group);

    const packet = { group, wire, trail, head, event, kind: event.kind, duration, start: performance.now(), from, to, kindClass };
    route(packet);
    packets.add(packet);

    while (packets.size > 48) {
      const oldest = packets.values().next().value;
      oldest.group.remove();
      packets.delete(oldest);
    }
    requestTick();
  }

  function route(packet) {
    // Two nodes can cross while they move.
    if (packet.length && apart(packet.from.point, packet.to.point) < 1) return;
    const d = curvePath(packet.from.point, packet.to.point, packet.kind);
    packet.wire.setAttribute("d", d);
    packet.trail.setAttribute("d", d);
    packet.length = packet.trail.getTotalLength();
  }

  function redrawPackets() {
    for (const packet of packets) route(packet);
  }

  function requestTick() {
    if (frame === null) frame = requestAnimationFrame(tick);
  }

  function tick(now) {
    if (movedAt !== null) {
      const progress = Math.min(1, Math.max(0, now - movedAt) / MOVE_MS);
      for (const item of movable()) {
        place(item, between(item.from, item.target, ease(progress)));
      }
      redrawPackets();
      if (progress === 1) movedAt = null;
    }

    for (const packet of packets) {
      const progress = Math.min(1, Math.max(0, now - packet.start) / packet.duration);
      const head = ease(progress) * packet.length;
      const tail = Math.max(0, head - TRAIL_LENGTH);
      const point = packet.trail.getPointAtLength(head);
      packet.trail.style.strokeDasharray = `${head - tail} ${packet.length}`;
      packet.trail.style.strokeDashoffset = `${-tail}`;
      packet.head.setAttribute("cx", point.x);
      packet.head.setAttribute("cy", point.y);

      if (progress >= 1) {
        packets.delete(packet);
        packet.group.classList.add("is-done");
        window.setTimeout(() => packet.group.remove(), 320);
        if (!packet.to.ghost) {
          flash(packet.to, "is-receiving");
          ripple(packet.to, packet.kindClass);
        }
      }
    }

    frame = packets.size > 0 || movedAt !== null ? requestAnimationFrame(tick) : null;
  }

  // Drop the messages in flight that no longer matter.
  function filterMessages(shows) {
    for (const packet of packets) {
      if (shows(packet.event)) continue;
      packet.group.remove();
      packets.delete(packet);
    }
  }

  function clearMessages() {
    packets.clear();
    messageLayer.replaceChildren();
  }

  return { render, clear, setCenter, setFocus, setBuckets, highlight, setData, showOperation, showMessage, filterMessages, clearMessages };
}
