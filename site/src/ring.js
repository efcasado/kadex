import { isReply, messageClass } from "./messages.js";
import { branchBucket, prefixFraction, prefixTree, toBits } from "./tree.js";

const SVG_NS = "http://www.w3.org/2000/svg";
export const ID_SPACE = 1n << 160n;

const CENTER = 320;
const NODE_RADIUS = 214;
const BAND_RADIUS = 238;
// The title sits inside the root of the prefix tree.
const ROOT_RADIUS = 92;
const LEVEL_HEIGHT = 18;
const DEEPEST_RADIUS = 190;
// Outside the key badges.
const KEY_RADIUS = 262;
const CAPTION_WIDTH = 15;
const MAX_BANDS = 8;
const TRAIL_LENGTH = 54;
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

function branchRadius(depth) {
  return Math.min(ROOT_RADIUS + depth * LEVEL_HEIGHT, DEEPEST_RADIUS);
}

// Turn along the parent's level, then go straight out to the child.
export function branchPath(prefix, leaf, leafRadius = NODE_RADIUS) {
  const parent = prefix.slice(0, -1);
  const inner = branchRadius(parent.length);
  const from = prefixFraction(parent);
  const to = leaf ? idFraction(leaf) : prefixFraction(prefix);
  const turn = pointAt(to, inner);
  const end = pointAt(to, leaf ? leafRadius : branchRadius(prefix.length));
  const line = `${turn.x} ${turn.y} L ${end.x} ${end.y}`;
  if (parent === "") return `M ${line}`;
  const start = pointAt(from, inner);
  return `M ${start.x} ${start.y} A ${inner} ${inner} 0 0 ${to > from ? 1 : 0} ${line}`;
}

export function wrapCaption(caption, width = CAPTION_WIDTH) {
  const glue = caption.includes(" · ") ? " · " : " ";
  const lines = [];
  for (const part of caption.split(glue)) {
    const joined = lines.length ? lines.at(-1) + glue + part : part;
    if (lines.length && joined.length <= width) lines[lines.length - 1] = joined;
    else lines.push(part);
  }
  return lines;
}

const ease = (t) => (t < 0.5 ? 2 * t * t : 1 - (-2 * t + 2) ** 2 / 2);

export function createRing(container, { onSelect }) {
  container.innerHTML = `
    <svg class="topology" viewBox="0 0 640 640" role="group" aria-label="Kadex identifier ring">
      <defs>
        <radialGradient id="ring-glow">
          <stop offset="55%" stop-color="#7c6cf2" stop-opacity="0" />
          <stop offset="72%" stop-color="#7c6cf2" stop-opacity="0.07" />
          <stop offset="100%" stop-color="#7c6cf2" stop-opacity="0" />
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
      <g class="tree-layer" aria-hidden="true"></g>
      <g class="route-layer" aria-hidden="true"></g>
      <g class="ring-center" aria-hidden="true">
        <circle class="tree-root" cx="320" cy="320" r="${ROOT_RADIUS}" />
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
  const routeLayer = layer("route-layer");
  const bandLayer = layer("band-layer");
  const treeLayer = layer("tree-layer");
  const centerTitle = layer("center-title");
  const centerCaption = layer("center-caption");
  const reducedMotion = window.matchMedia("(prefers-reduced-motion: reduce)");
  const nodes = new Map();
  const routes = new Map();
  const packets = new Set();
  const branches = new Map();
  const keyMarker = svg("path", { class: "key-marker", d: "M 0 -8 L 8 0 L 0 8 L -8 0 Z", display: "none" });
  treeLayer.append(keyMarker);
  let liveIds = [];
  let activeRecord = null;
  let contactBits = [];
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

  function createNode(node, label) {
    const point = pointForId(node.id);
    const group = svg("g", {
      class: "node is-entering",
      transform: `translate(${point.x} ${point.y})`,
      role: "button",
      tabindex: "0",
      "data-key": node.key,
      "aria-label": `Inspect node ${label}, identifier ${node.id}`,
      "aria-expanded": "false",
      "aria-controls": "inspector",
    });
    // Orient the wider axis radially so adjacent targets stay separate.
    const hit = svg("ellipse", {
      class: "node-hit", rx: 24, ry: 24, transform: `rotate(${point.angle * 180 / Math.PI})`,
    });
    const body = svg("g", { class: "node-body" });
    body.append(
      svg("circle", { class: "node-halo", r: 22 }),
      svg("circle", { class: "node-core", r: 15 }),
      svg("text", { class: "node-label", dy: "0.35em", "text-anchor": "middle" }, label),
    );
    const badge = svg("g", { class: "node-count", display: "none" });
    const count = svg("text", { "text-anchor": "middle", dy: "0.35em" });
    badge.append(svg("circle", { r: 10 }), count);
    group.append(svg("title", {}, `Node ${label} · ${node.id}`), hit, body, badge);
    group.addEventListener("click", () => onSelect(node.key));
    group.addEventListener("keydown", (event) => {
      if (event.key === "Enter" || event.key === " ") {
        event.preventDefault();
        onSelect(node.key);
      }
    });
    group.addEventListener("animationend", () => group.classList.remove("is-entering"), { once: true });
    nodeLayer.append(group);
    return { key: node.key, id: node.id, label, point, group, badge, count, ghostTimer: null };
  }

  function retire(entry) {
    entry.group.classList.remove("is-joining");
    entry.group.classList.add("is-ghost");
    entry.group.removeAttribute("role");
    entry.group.removeAttribute("tabindex");
    entry.group.removeAttribute("aria-expanded");
    entry.group.removeAttribute("aria-controls");
    entry.group.setAttribute("aria-hidden", "true");
    entry.group.querySelector("title").textContent = `Node ${entry.label} · stopped`;
    entry.ghost = true;
    // Nodes keep pinging a stopped contact, so messages must not keep it here.
    entry.ghostTimer = window.setTimeout(() => {
      entry.group.remove();
      nodes.delete(entry.key);
    }, GHOST_MS);
  }

  // With a node selected, color the branches to its contacts by bucket.
  // Otherwise mark the way to the active key and to the nodes that hold it.
  function drawTree() {
    const source = nodes.get(selected);
    const sourceBits = source && toBits(source.id);
    const key = source || !activeRecord || liveIds.length === 0 ? null : activeRecord.id;
    const keyBits = key && toBits(key);
    const holders = key ? [...activeRecord.holders.keys()].map((node) => nodes.get(node)).filter(Boolean) : [];
    const holderBits = holders.map((entry) => toBits(entry.id));
    const seen = new Set();

    for (const { prefix, leaf } of prefixTree(key ? [...liveIds, key] : liveIds)) {
      seen.add(prefix);
      let branch = branches.get(prefix);
      if (!branch) {
        branch = svg("path", { class: "branch" });
        treeLayer.insertBefore(branch, keyMarker);
        branch.dataset.prefix = prefix;
        branches.set(prefix, branch);
      }
      const bucket = source ? branchBucket(prefix, sourceBits) : null;
      branch.setAttribute("d", branchPath(prefix, leaf, leaf === key ? KEY_RADIUS : NODE_RADIUS));
      branch.classList.toggle("is-path", Boolean(source) && bucket === null);
      branch.classList.toggle("is-contact", bucket !== null && contactBits.some((bits) => bits.startsWith(prefix)));
      branch.classList.toggle("is-key", Boolean(key) && keyBits.startsWith(prefix));
      branch.classList.toggle("is-copy", holderBits.some((bits) => bits.startsWith(prefix)));
      if (bucket === null) {
        delete branch.dataset.index;
        branch.style.removeProperty("--bucket");
      } else {
        branch.dataset.index = bucket;
        branch.style.setProperty("--bucket", `var(--bucket-${Math.min(bucket, 5)})`);
      }
    }

    for (const [prefix, branch] of branches) {
      if (seen.has(prefix)) continue;
      branch.remove();
      branches.delete(prefix);
    }

    if (key) {
      const { x, y } = pointForId(key, CENTER, CENTER, KEY_RADIUS);
      keyMarker.setAttribute("transform", `translate(${x} ${y})`);
      keyMarker.removeAttribute("display");
    } else {
      keyMarker.setAttribute("display", "none");
    }
  }

  function render(snapshot) {
    liveIds = snapshot.nodes.map((node) => node.id);
    const live = new Set(snapshot.nodes.map((node) => node.key));

    const labels = nodePrefixes(snapshot.nodes, 2);
    for (const node of snapshot.nodes) {
      const label = labels.get(node.key);
      if (!nodes.has(node.key)) nodes.set(node.key, createNode(node, label));
      const entry = nodes.get(node.key);
      if (entry.label !== label) {
        entry.label = label;
        entry.group.querySelector(".node-label").textContent = label;
      }
      entry.group.classList.toggle("is-joining", node.joining);
    }

    const points = snapshot.nodes.map((node) => nodes.get(node.key).point);
    const distance = (a, b) => Math.hypot(a.x - b.x, a.y - b.y);
    // Nodes are in identifier order, including the pair across the zero mark.
    const dense = points.length > 1 && points.some((point, i) => distance(point, points[(i + 1) % points.length]) < 66);
    container.classList.toggle("is-dense", dense);

    for (const entry of nodes.values()) {
      if (!entry.ghost && !live.has(entry.key)) retire(entry);
      if (entry.ghost && points.some((point) => distance(point, entry.point) < 35)) {
        window.clearTimeout(entry.ghostTimer);
        entry.group.remove();
        nodes.delete(entry.key);
      }
    }
    drawTree();
  }

  function clear() {
    for (const entry of nodes.values()) window.clearTimeout(entry.ghostTimer);
    nodes.clear();
    nodeLayer.replaceChildren();
    liveIds = [];
    activeRecord = null;
    clearMessages();
    setRoutes(null, []);
  }

  function setCenter(title, caption) {
    const lines = wrapCaption(caption);
    const rise = (lines.length - 1) * 9;
    centerTitle.textContent = title;
    centerTitle.setAttribute("y", 314 - rise);
    centerCaption.setAttribute("y", 344 - rise);
    centerCaption.replaceChildren(
      ...lines.map((line, index) => svg("tspan", { x: CENTER, dy: index ? "1.35em" : 0 }, line)),
    );
  }

  function updateSelection(key) {
    selected = key;

    for (const entry of nodes.values()) {
      const isSelected = entry.key === key;
      entry.group.classList.toggle("is-selected", isSelected);
      if (!entry.ghost) entry.group.setAttribute("aria-expanded", String(isSelected));
    }
  }

  function setRoutes(id, buckets) {
    const source = nodes.get(selected);
    const seen = new Set();
    bandLayer.replaceChildren();
    contactBits = [];

    for (const entry of nodes.values()) {
      entry.group.classList.remove("is-contact");
      entry.group.style.removeProperty("--bucket");
    }

    if (id && source) {
      const deepest = Math.max(-1, ...buckets.map((bucket) => bucket.index));
      const filled = new Set(buckets.filter((bucket) => bucket.contacts.length > 0).map((bucket) => bucket.index));

      contactBits = buckets.flatMap((bucket) => bucket.contacts)
        .filter((contact) => contact.online)
        .map((contact) => toBits(contact.id));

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
        route.animate({ opacity: 0 }, { duration: 400 }).onfinish = () => route.remove();
      }
    }
    drawTree();
  }

  function highlight({ key = null, keys = key === null ? [] : [key], index = null } = {}) {
    container.classList.toggle("is-focusing", keys.length > 0 || index !== null);

    for (const route of routes.values()) {
      const hot = keys.includes(Number(route.dataset.key)) || (index !== null && Number(route.dataset.index) === index);
      route.classList.toggle("is-hot", hot);
    }

    for (const mark of container.querySelectorAll(".band-layer [data-index], .branch")) {
      mark.classList.toggle("is-hot", index !== null && Number(mark.dataset.index) === index);
    }

    for (const entry of nodes.values()) {
      entry.group.classList.toggle("is-hot", keys.includes(entry.key));
    }
  }

  function setData(active, liveKeys) {
    activeRecord = active;
    drawTree();
    for (const entry of nodes.values()) {
      const kind = !entry.ghost && selected === null && active?.holders.get(entry.key);
      entry.group.classList.toggle("has-copy", kind === "value");
      entry.group.classList.toggle("has-tombstone", kind === "tombstone");
      const names = liveKeys.get(entry.key);
      if (entry.ghost || !names) {
        entry.badge.setAttribute("display", "none");
      } else {
        // Keep counts clear of the bucket arcs while inspecting a node.
        const offset = (selected === null ? 27 : -27) / NODE_RADIUS;
        const x = (entry.point.x - CENTER) * offset;
        const y = (entry.point.y - CENTER) * offset;
        entry.badge.setAttribute("transform", `translate(${x} ${y})`);
        entry.count.textContent = names.length > 99 ? "99+" : String(names.length);
        entry.badge.removeAttribute("display");
      }
      if (entry.ghost) continue;
      const joining = entry.group.classList.contains("is-joining") ? ", joining" : "";
      const hint = `Node ${entry.label}${joining} · ${entry.id}${names ? " · " + names.join(", ") : ""}`;
      entry.group.querySelector("title").textContent = hint;
      const count = names?.length ?? 0;
      const status = kind === "value" ? ", holds selected key" : kind === "tombstone" ? ", deletion marker" : "";
      entry.group.setAttribute("aria-label", `Inspect node ${entry.label}${joining}, ${count} ${count === 1 ? "key" : "keys"}${status}`);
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

    const d = curvePath(from.point, to.point, event.kind);
    const group = svg("g", { class: `packet ${kindClass}${to.ghost ? " is-lost" : ""}` });
    const wire = svg("path", { class: "packet-wire", d });
    const trail = svg("path", { class: "packet-trail", d });
    const head = svg("circle", { class: "packet-head", r: 3.6, filter: "url(#packet-glow)" });
    group.append(wire, trail, head);
    messageLayer.append(group);

    const length = trail.getTotalLength();
    packets.add({ group, trail, head, length, duration, start: performance.now(), to, kindClass });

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
          ripple(packet.to, packet.kindClass);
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

  return { render, clear, setCenter, updateSelection, setRoutes, highlight, setData, showOperation, showMessage, clearMessages };
}
