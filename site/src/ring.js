const SVG_NS = "http://www.w3.org/2000/svg";
export const ID_SPACE = 1n << 160n;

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

export function pointForId(id, centerX = 320, centerY = 320, radius = 214) {
  const angle = idFraction(id) * Math.PI * 2 - Math.PI / 2;
  return {
    x: centerX + Math.cos(angle) * radius,
    y: centerY + Math.sin(angle) * radius,
    angle,
  };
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
  const inset = Math.min(30, distance / 3);
  const start = { x: from.x + ux * inset, y: from.y + uy * inset };
  const end = { x: to.x - ux * inset, y: to.y - uy * inset };
  const direction = kind === "PONG" || kind === "NODES" ? -1 : 1;
  const bend = Math.min(84, distance * 0.24) * direction;
  const middleX = (start.x + end.x) / 2;
  const middleY = (start.y + end.y) / 2;
  const controlX = middleX - uy * bend;
  const controlY = middleY + ux * bend;

  return `M ${start.x} ${start.y} Q ${controlX} ${controlY} ${end.x} ${end.y}`;
}

export function randomId(random = globalThis.crypto) {
  const bytes = new Uint8Array(20);
  random.getRandomValues(bytes);
  return [...bytes].map((byte) => byte.toString(16).padStart(2, "0")).join("");
}

function svgElement(name, attributes = {}, text = null) {
  const element = document.createElementNS(SVG_NS, name);

  for (const [key, value] of Object.entries(attributes)) {
    element.setAttribute(key, String(value));
  }

  if (text !== null) {
    element.textContent = text;
  }

  return element;
}

export function createRing(container, { onSelect }) {
  container.innerHTML = `
    <svg class="topology" viewBox="40 40 560 560" role="group" aria-label="Interactive Kadex identifier ring">
      <defs>
        <radialGradient id="ring-halo-gradient">
          <stop offset="0%" stop-color="#8b7cf6" stop-opacity="0.1" />
          <stop offset="70%" stop-color="#8b7cf6" stop-opacity="0.03" />
          <stop offset="100%" stop-color="#8b7cf6" stop-opacity="0" />
        </radialGradient>
      </defs>
      <circle cx="320" cy="320" r="292" fill="url(#ring-halo-gradient)" />
      <g class="ring-ticks" aria-hidden="true"></g>
      <circle class="ring-track ring-track-outer" cx="320" cy="320" r="246" />
      <circle class="ring-track" cx="320" cy="320" r="214" />
      <g class="message-layer" aria-hidden="true"></g>
      <g class="target-layer" aria-hidden="true"></g>
      <g class="node-layer"></g>
      <g class="ring-center" aria-hidden="true">
        <text class="center-count" x="320" y="312" text-anchor="middle">0</text>
        <text class="center-caption" x="320" y="340" text-anchor="middle">nodes in the ring</text>
        <text class="center-subcaption" x="320" y="364" text-anchor="middle">160-bit ID space</text>
      </g>
    </svg>
  `;

  const nodeLayer = container.querySelector(".node-layer");
  const messageLayer = container.querySelector(".message-layer");
  const targetLayer = container.querySelector(".target-layer");
  const ticks = container.querySelector(".ring-ticks");
  const centerCount = container.querySelector(".center-count");
  const centerCaption = container.querySelector(".center-caption");
  const centerSubcaption = container.querySelector(".center-subcaption");
  let nodes = [];
  let nodePoints = new Map();
  let resultKeys = new Set();

  for (let index = 0; index < 60; index += 1) {
    const angle = (index / 60) * Math.PI * 2 - Math.PI / 2;
    const inner = index % 5 === 0 ? 251 : 255;
    const outer = 260;
    ticks.append(
      svgElement("line", {
        x1: 320 + Math.cos(angle) * inner,
        y1: 320 + Math.sin(angle) * inner,
        x2: 320 + Math.cos(angle) * outer,
        y2: 320 + Math.sin(angle) * outer,
        class: index % 5 === 0 ? "ring-tick ring-tick-major" : "ring-tick",
      }),
    );
  }

  function nodeByKey(key) {
    return nodes.find((node) => node.key === key);
  }

  function render(snapshot) {
    nodes = snapshot.nodes;
    nodePoints = new Map();
    nodeLayer.replaceChildren();
    centerCount.textContent = String(snapshot.count);

    for (const node of nodes) {
      const point = pointForId(node.id);
      nodePoints.set(node.key, point);
      const group = svgElement("g", {
        class: "node",
        transform: `translate(${point.x} ${point.y})`,
        role: "button",
        tabindex: "0",
        "data-key": node.key,
        "aria-label": `Inspect node ${node.label}, identifier ${node.id}`,
        "aria-pressed": "false",
      });
      const title = svgElement("title", {}, `Node ${node.label} · ${node.id}`);
      const halo = svgElement("circle", { class: "node-halo", r: 34 });
      const core = svgElement("circle", { class: "node-core", r: 24 });
      const label = svgElement("text", { class: "node-label", y: 5, "text-anchor": "middle" }, node.label);
      const id = svgElement("text", { class: "node-id", y: 47, "text-anchor": "middle" }, node.short_id);

      group.append(title, halo, core, label, id);
      group.addEventListener("click", () => onSelect(node.key));
      group.addEventListener("keydown", (event) => {
        if (event.key === "Enter" || event.key === " ") {
          event.preventDefault();
          onSelect(node.key);
        }
      });
      nodeLayer.append(group);
    }
  }

  function renderTarget(targetId) {
    targetLayer.replaceChildren();

    if (!targetId || nodes.some((node) => node.id === targetId)) {
      return;
    }

    const point = pointForId(targetId);
    const group = svgElement("g", {
      class: "target-marker",
      transform: `translate(${point.x} ${point.y})`,
    });
    group.append(
      svgElement("circle", { r: 12 }),
      svgElement("path", { d: "M -18 0 H -8 M 8 0 H 18 M 0 -18 V -8 M 0 8 V 18" }),
    );
    targetLayer.append(group);
  }

  function updateSelection({ selected, target, targetId }) {
    for (const group of nodeLayer.querySelectorAll(".node")) {
      const key = Number(group.dataset.key);
      const isSelected = key === selected;
      group.classList.toggle("is-selected", isSelected);
      group.classList.toggle("is-target", key === target);
      group.classList.toggle("is-result", resultKeys.has(key));
      group.setAttribute("aria-pressed", String(isSelected));
    }

    renderTarget(targetId);
    const selectedNode = nodeByKey(selected);
    centerCaption.textContent = selectedNode ? `Node ${selectedNode.label} selected` : "nodes in the ring";
    centerSubcaption.textContent = resultKeys.size > 0 ? `${resultKeys.size} closest contacts` : "160-bit ID space";
  }

  function setResults(contacts) {
    resultKeys = new Set(contacts.map((contact) => contact.key).filter(Number.isInteger));
  }

  function showMessage(event) {
    const from = nodePoints.get(event.from);
    const to = nodePoints.get(event.to);

    if (!from || !to) {
      return;
    }

    const pathData = curvePath(from, to, event.kind);
    const path = svgElement("path", {
      d: pathData,
      class: `message-path message-${event.kind.toLowerCase()}`,
    });
    const packet = svgElement("circle", {
      r: event.kind === "FIND_NODE" || event.kind === "NODES" ? 5 : 4,
      class: `message-packet message-${event.kind.toLowerCase()}`,
    });

    if (!window.matchMedia("(prefers-reduced-motion: reduce)").matches) {
      packet.append(svgElement("animateMotion", { dur: "850ms", path: pathData, fill: "freeze" }));
    }

    messageLayer.append(path, packet);

    while (messageLayer.childElementCount > 36) {
      messageLayer.firstElementChild.remove();
      messageLayer.firstElementChild?.remove();
    }

    window.setTimeout(() => {
      path.remove();
      packet.remove();
    }, 1_150);
  }

  function clearMessages() {
    messageLayer.replaceChildren();
  }

  function clearResults() {
    resultKeys = new Set();
  }

  return { render, updateSelection, setResults, showMessage, clearMessages, clearResults, nodeByKey };
}
