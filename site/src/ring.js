const SVG_NS = "http://www.w3.org/2000/svg";
export const ID_SPACE = 1n << 160n;

const CENTER = 320;
const NODE_RADIUS = 214;
const BAND_RADIUS = 238;
const MAX_BANDS = 8;
const TRAIL_LENGTH = 54;
const MIN_FLIGHT_MS = 120;
const GHOST_MS = 25_000;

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

export function bucketRange(id, index) {
  const shift = 159n - BigInt(index);
  const start = ((BigInt(`0x${normalizeId(id)}`) >> shift) ^ 1n) << shift;
  return { start: Number(start >> 100n) / 2 ** 60, size: 2 ** -(index + 1) };
}

export function labelForKey(key) {
  if (key <= 26) return String.fromCharCode(64 + key);
  return labelForKey(Math.floor((key - 1) / 26)) + String.fromCharCode(65 + ((key - 1) % 26));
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

export function isReply(kind) {
  return ["PONG", "NODES", "VALUE", "ACCEPTED", "EXISTS", "DELETED", "REFUSED"].includes(kind);
}

export function messageFamily(kind) {
  if (kind === "FIND_NODE" || kind === "NODES") return "lookup";
  if (kind === "PING" || kind === "PONG") return "liveness";
  if (["STORE", "DELETE", "ACCEPTED", "REFUSED", "EXISTS", "DELETED", "FIND_VALUE", "VALUE"].includes(kind)) return "data";
  return "other";
}

export function randomId(random = globalThis.crypto) {
  const bytes = new Uint8Array(20);
  random.getRandomValues(bytes);
  return [...bytes].map((byte) => byte.toString(16).padStart(2, "0")).join("");
}

function svg(name, attributes = {}, text = null) {
  const element = document.createElementNS(SVG_NS, name);

  for (const [key, value] of Object.entries(attributes)) {
    element.setAttribute(key, String(value));
  }

  if (text !== null) element.textContent = text;
  return element;
}

function arcPath(radius, from, to) {
  const start = pointAt(from, radius);
  const end = pointAt(to, radius);
  const large = to - from > 0.5 ? 1 : 0;
  return `M ${start.x} ${start.y} A ${radius} ${radius} 0 ${large} 1 ${end.x} ${end.y}`;
}

function chordPath(from, to) {
  const controlX = CENTER + ((from.x + to.x) / 2 - CENTER) * 0.32;
  const controlY = CENTER + ((from.y + to.y) / 2 - CENTER) * 0.32;
  return `M ${from.x} ${from.y} Q ${controlX} ${controlY} ${to.x} ${to.y}`;
}

// Bend each link by a fraction of its length. A key can sit close to
// a holder, where pulling the curve toward the center would fold it back.
function replicaPath(from, to) {
  const dx = to.x - from.x;
  const dy = to.y - from.y;
  const x = from.x + dx / 2 - dy * 0.14;
  const y = from.y + dy / 2 + dx * 0.14;
  return `M ${from.x} ${from.y} Q ${x} ${y} ${to.x} ${to.y}`;
}

const ease = (t) => (t < 0.5 ? 2 * t * t : 1 - (-2 * t + 2) ** 2 / 2);

// Project onto the same track as the nodes. If symbols would overlap,
// nudge the diamond along the track by the smallest whole degree that fits.
export function keyPoint(id, nodePoints, keyPoints) {
  const fraction = idFraction(id);
  for (let step = 0; step <= 24; step += 1) {
    const degrees = step % 2 ? (step + 1) / 2 : -step / 2;
    const point = pointAt(fraction + degrees / 360, NODE_RADIUS);
    const distance = (other) => Math.hypot(point.x - other.x, point.y - other.y);
    if (nodePoints.every((node) => distance(node) >= 41) &&
        keyPoints.every((key) => distance(key) >= 31)) return point;
  }
  return null;
}

export function createRing(container, { onSelect, onKey }) {
  container.innerHTML = `
    <svg class="topology" viewBox="0 0 640 640" role="group" aria-label="Kadex identifier ring">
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
      <g class="ring-scale" aria-hidden="true"></g>
      <circle class="ring-track" cx="320" cy="320" r="${NODE_RADIUS}" />
      <g class="band-layer" aria-hidden="true"></g>
      <g class="route-layer" aria-hidden="true"></g>
      <g class="replica-layer" aria-hidden="true"></g>
      <g class="ring-center" aria-hidden="true">
        <circle cx="320" cy="320" r="92" fill="url(#center-fade)" />
        <text class="center-title" x="320" y="314" text-anchor="middle"></text>
        <text class="center-caption" x="320" y="342" text-anchor="middle"></text>
      </g>
      <g class="message-layer" aria-hidden="true"></g>
      <g class="key-layer"></g>
      <g class="node-layer"></g>
    </svg>
  `;

  const layer = (name) => container.querySelector(`.${name}`);
  const nodeLayer = layer("node-layer");
  const messageLayer = layer("message-layer");
  const routeLayer = layer("route-layer");
  const bandLayer = layer("band-layer");
  const replicaLayer = layer("replica-layer");
  const keyLayer = layer("key-layer");
  const centerTitle = layer("center-title");
  const centerCaption = layer("center-caption");
  const reducedMotion = window.matchMedia("(prefers-reduced-motion: reduce)");
  const nodes = new Map();
  const routes = new Map();
  const packets = new Set();
  let selected = null;
  let frame = null;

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
    const point = pointForId(node.id);
    const group = svg("g", {
      class: "node is-entering",
      transform: `translate(${point.x} ${point.y})`,
      role: "button",
      tabindex: "0",
      "data-key": node.key,
      "aria-label": `Inspect node ${node.label}, identifier ${node.id}`,
      "aria-pressed": "false",
    });
    const body = svg("g", { class: "node-body" });
    body.append(
      svg("circle", { class: "node-hit", r: 24 }),
      svg("circle", { class: "node-halo", r: 22 }),
      svg("circle", { class: "node-core", r: 15 }),
      svg("text", { class: "node-label", y: 4.5, "text-anchor": "middle" }, node.label),
    );
    group.append(svg("title", {}, `Node ${node.label} · ${node.id}`), body);
    group.addEventListener("click", () => onSelect(node.key));
    group.addEventListener("keydown", (event) => {
      if (event.key === "Enter" || event.key === " ") {
        event.preventDefault();
        onSelect(node.key);
      }
    });
    group.addEventListener("animationend", () => group.classList.remove("is-entering"), { once: true });
    nodeLayer.append(group);
    return { key: node.key, id: node.id, label: node.label, point, group, ghostTimer: null };
  }

  function retire(entry) {
    entry.group.classList.add("is-ghost");
    entry.group.removeAttribute("role");
    entry.group.removeAttribute("tabindex");
    entry.group.removeAttribute("aria-pressed");
    entry.group.setAttribute("aria-hidden", "true");
    entry.group.querySelector("title").textContent = `Node ${entry.label} · stopped`;
    entry.ghost = true;
    touchGhost(entry);
  }

  function touchGhost(entry) {
    window.clearTimeout(entry.ghostTimer);
    entry.ghostTimer = window.setTimeout(() => {
      entry.group.remove();
      nodes.delete(entry.key);
    }, GHOST_MS);
  }

  function render(snapshot) {
    const live = new Set(snapshot.nodes.map((node) => node.key));

    for (const node of snapshot.nodes) {
      if (!nodes.has(node.key)) nodes.set(node.key, createNode(node));
    }

    for (const entry of nodes.values()) {
      if (!entry.ghost && !live.has(entry.key)) retire(entry);
    }
  }

  function clear() {
    for (const entry of nodes.values()) window.clearTimeout(entry.ghostTimer);
    nodes.clear();
    nodeLayer.replaceChildren();
    clearMessages();
    setRoutes(null, []);
    setData(null);
  }

  function setCenter(title, caption) {
    centerTitle.textContent = title;
    centerCaption.textContent = caption;
  }

  function updateSelection(key) {
    selected = key;

    for (const entry of nodes.values()) {
      const isSelected = entry.key === key;
      entry.group.classList.toggle("is-selected", isSelected);
      if (!entry.ghost) entry.group.setAttribute("aria-pressed", String(isSelected));
    }
  }

  function setRoutes(id, buckets) {
    const source = nodes.get(selected);
    const seen = new Set();
    bandLayer.replaceChildren();

    for (const entry of nodes.values()) {
      entry.group.classList.remove("is-contact");
      entry.group.style.removeProperty("--bucket");
    }

    if (id && source) {
      const deepest = Math.max(-1, ...buckets.map((bucket) => bucket.index));
      const filled = new Set(buckets.filter((bucket) => bucket.contacts.length > 0).map((bucket) => bucket.index));

      for (let index = 0; index <= Math.min(MAX_BANDS - 1, deepest + 1); index += 1) {
        const { start, size } = bucketRange(id, index);
        const gap = Math.min(0.0025, size / 6);
        const arc = svg("path", {
          d: arcPath(BAND_RADIUS, start + gap, start + size - gap),
          class: `band ${filled.has(index) ? "is-filled" : ""}`,
          "data-index": index,
        });
        arc.style.setProperty("--bucket", `var(--bucket-${Math.min(index, 5)})`);
        bandLayer.append(arc);

        if (size >= 1 / 32) {
          const point = pointAt(start + size * (index === 0 ? 0.3 : 0.5), BAND_RADIUS + 15);
          bandLayer.append(
            svg("text", {
              class: "band-label",
              x: point.x,
              y: point.y + 3.5,
              "text-anchor": "middle",
              "data-index": index,
            }, `#${index}`),
          );
        }
      }

      for (const bucket of buckets) {
        const color = `var(--bucket-${Math.min(bucket.index, 5)})`;
        const members = [
          ...bucket.contacts.map((contact) => ({ contact, waiting: false })),
          ...bucket.replacements.map((contact) => ({ contact, waiting: true })),
        ];

        for (const { contact, waiting } of members) {
          const target = nodes.get(contact.key);
          if (!target || target === source) continue;
          const routeKey = `${contact.key}`;
          seen.add(routeKey);
          if (!waiting) {
            target.group.classList.add("is-contact");
            target.group.style.setProperty("--bucket", color);
          }

          let route = routes.get(routeKey);
          const d = chordPath(source.point, target.point);
          if (!route) {
            route = svg("path", { class: "route", pathLength: 1 });
            routeLayer.append(route);
            routes.set(routeKey, route);
            if (!reducedMotion.matches) {
              route.animate([{ strokeDashoffset: 1 }, { strokeDashoffset: 0 }], {
                duration: 700,
                easing: "cubic-bezier(.2,.7,.2,1)",
              });
            }
          }
          route.setAttribute("d", d);
          route.dataset.index = bucket.index;
          route.dataset.key = contact.key;
          route.style.setProperty("--bucket", color);
          route.classList.toggle("is-waiting", waiting);
          route.classList.toggle("is-offline", !contact.online);
        }
      }
    }

    for (const [routeKey, route] of routes) {
      if (seen.has(routeKey)) continue;
      routes.delete(routeKey);
      if (reducedMotion.matches) {
        route.remove();
      } else {
        route.animate([{ opacity: 1 }, { opacity: 0 }], { duration: 400 }).onfinish = () => route.remove();
      }
    }
  }

  function highlight({ key = null, keys = key === null ? [] : [key], index = null } = {}) {
    container.classList.toggle("is-focusing", keys.length > 0 || index !== null);

    for (const route of routes.values()) {
      const hot = keys.includes(Number(route.dataset.key)) || (index !== null && Number(route.dataset.index) === index);
      route.classList.toggle("is-hot", hot);
    }

    for (const band of bandLayer.querySelectorAll("[data-index]")) {
      band.classList.toggle("is-hot", index !== null && Number(band.dataset.index) === index);
    }

    for (const entry of nodes.values()) {
      entry.group.classList.toggle("is-hot", keys.includes(entry.key));
    }
  }

  function drawKey(record, point, active) {
    const marker = svg("g", {
      class: active ? "key-marker is-active" : "key-marker",
      transform: `translate(${point.x} ${point.y})`,
      role: "button",
      tabindex: "0",
      "aria-label": `Show key ${record.name}`,
      "aria-pressed": active,
    });
    marker.append(
      svg("title", {}, `${record.name} · ${record.id}`),
      svg("circle", { class: "key-hit", r: 16 }),
      svg("circle", { class: "key-disc", r: active ? 14 : 11 }),
      svg("path", { d: active ? "M0 -7 7 0 0 7 -7 0Z" : "M0 -6 6 0 0 6 -6 0Z" }),
    );
    marker.addEventListener("click", () => onKey(record));
    marker.addEventListener("keydown", (event) => {
      if (event.key === "Enter" || event.key === " ") {
        event.preventDefault();
        onKey(record);
      }
    });
    keyLayer.append(marker);
  }

  function setData(active, records = []) {
    replicaLayer.replaceChildren();
    keyLayer.replaceChildren();
    const nodePoints = [];
    for (const entry of nodes.values()) {
      if (!entry.ghost) nodePoints.push(entry.point);
      const kind = selected === null && active?.holders.get(entry.key);
      entry.group.classList.toggle("has-copy", kind === "value");
      entry.group.classList.toggle("has-tombstone", kind === "tombstone");
    }
    if (!active) return;

    // Give the active key priority. Dense clusters remain selectable in Keys.
    const points = [];
    for (const record of new Set([active, ...records])) {
      if (!record.holders.size && record !== active) continue;
      const point = keyPoint(record.id, nodePoints, points);
      if (!point) continue;
      points.push(point);
      drawKey(record, point, record === active && selected === null);
      if (record !== active || selected !== null) continue;
      for (const [key, kind] of record.holders) {
        const node = nodes.get(key);
        if (!node || node.ghost) continue;
        replicaLayer.append(svg("path", {
          class: `replica-link ${kind}`,
          d: replicaPath(point, node.point),
        }));
      }
    }
  }

  function flash(entry, className) {
    const body = entry.group.querySelector(".node-body");
    body.classList.remove(className);
    void body.getBoundingClientRect();
    body.classList.add(className);
  }

  function ripple(entry, kind) {
    const circle = svg("circle", { class: `ripple kind-${messageFamily(kind)}`, r: 16 });
    entry.group.insertBefore(circle, entry.group.querySelector(".node-body"));
    circle.addEventListener("animationend", () => circle.remove(), { once: true });
  }

  function showMessage(event) {
    const from = nodes.get(event.from);
    const to = nodes.get(event.to);
    if (!from || !to || from === to) return;
    if (to.ghost) touchGhost(to);

    flash(from, "is-sending");

    const duration = Math.max(MIN_FLIGHT_MS, event.latency ?? 0);

    if (reducedMotion.matches) {
      window.setTimeout(() => flash(to, "is-receiving"), duration);
      return;
    }

    const family = messageFamily(event.kind);
    const d = curvePath(from.point, to.point, event.kind);
    const group = svg("g", { class: `packet kind-${family} ${isReply(event.kind) ? "is-reply" : ""} ${to.ghost ? "is-lost" : ""}` });
    const wire = svg("path", { class: "packet-wire", d });
    const trail = svg("path", { class: "packet-trail", d });
    const head = svg("circle", { class: "packet-head", r: 3.6, filter: "url(#packet-glow)" });
    group.append(wire, trail, head);
    messageLayer.append(group);

    const length = trail.getTotalLength();
    packets.add({ group, trail, head, length, duration, start: performance.now(), to, kind: event.kind });

    while (packets.size > 48) {
      const oldest = packets.values().next().value;
      oldest.group.remove();
      packets.delete(oldest);
    }

    if (frame === null) frame = requestAnimationFrame(tick);
  }

  function tick(now) {
    for (const packet of packets) {
      const progress = Math.min(1, (now - packet.start) / packet.duration);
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
          ripple(packet.to, packet.kind);
        }
      }
    }

    frame = packets.size > 0 ? requestAnimationFrame(tick) : null;
  }

  function clearMessages() {
    packets.clear();
    messageLayer.replaceChildren();
    if (frame !== null) cancelAnimationFrame(frame);
    frame = null;
  }

  return { render, clear, setCenter, updateSelection, setRoutes, highlight, setData, showMessage, clearMessages };
}
