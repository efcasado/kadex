import { Popcorn } from "@swmansion/popcorn";
import { createRing, labelForKey, messageFamily, isReply, randomId, shortId } from "./ring.js";

const INITIAL_NODES = 5;
const JOIN_PAUSE_MS = 650;
const MESSAGE_DELAY_MS = 120;
const MESSAGE_GAP_MS = 80;
const AMBIENT_INTERVAL_MS = 2_600;
const FEED_SIZE = 16;

const reducedMotion = window.matchMedia("(prefers-reduced-motion: reduce)").matches;
const byId = (id) => document.getElementById(id);
const elements = {
  addNode: byId("add-node"),
  removeNode: byId("remove-node"),
  reset: byId("reset"),
  ambient: byId("ambient"),
  nodeCount: byId("node-count"),
  messageCount: byId("message-count"),
  messageRate: byId("message-rate"),
  vmStatus: byId("vm-status"),
  vmStatusText: byId("vm-status-text"),
  bootMessage: byId("boot-message"),
  selectionHint: byId("selection-hint"),
  feed: byId("feed"),
  actionStatus: byId("action-status"),
  inspectorEmpty: byId("inspector-empty"),
  inspectorContent: byId("inspector-content"),
  nodePicker: byId("node-picker"),
  closeInspector: byId("close-inspector"),
  inspectorNodeLabel: byId("inspector-node-label"),
  inspectorNodeId: byId("inspector-node-id"),
  statContacts: byId("stat-contacts"),
  statBuckets: byId("stat-buckets"),
  statWaiting: byId("stat-waiting"),
  kNote: byId("k-note"),
  routingTable: byId("routing-table"),
  lookupForm: byId("lookup-form"),
  lookupTarget: byId("lookup-target"),
  lookup: byId("lookup"),
  lookupResult: byId("lookup-result"),
};

const state = {
  popcorn: null,
  snapshot: { nodes: [], count: 0, max_nodes: 10 },
  selected: null,
  results: [],
  targetId: null,
  busy: true,
  ready: false,
  failed: false,
  ambient: !reducedMotion,
  ambientInFlight: false,
  generation: 0,
  playbackEnd: 0,
  messageCount: 0,
  recent: [],
  inspectionSequence: 0,
  inspectionTimer: null,
  knownContacts: null,
  bucketSignatures: new Map(),
};

const ring = createRing(byId("ring"), { onSelect: selectNode });
const sleep = (ms) => new Promise((resolve) => window.setTimeout(resolve, ms));

function element(tag, className, text) {
  const node = document.createElement(tag);
  if (className) node.className = className;
  if (text !== undefined) node.textContent = text;
  return node;
}

function nodeByKey(key) {
  return state.snapshot.nodes.find((node) => node.key === key);
}

function groupedId(id) {
  return id.match(/.{8}/g).join(" ");
}

function setVmStatus(status, text) {
  elements.vmStatus.dataset.state = status;
  elements.vmStatusText.textContent = text;
}

function setStatus(message, isError = false) {
  elements.actionStatus.textContent = message;
  elements.actionStatus.classList.toggle("is-error", isError);
}

function setBusy(busy) {
  state.busy = busy;
  if (state.ready && !state.failed) {
    setVmStatus(busy ? "busy" : "ready", busy ? "Working" : "Live");
  }
  updateControls();
}

function updateControls() {
  const hasSelection = state.selected !== null;
  const unavailable = state.busy || state.failed || !state.ready;
  elements.addNode.disabled = unavailable || state.snapshot.count >= state.snapshot.max_nodes;
  elements.reset.disabled = unavailable;
  elements.removeNode.disabled = unavailable || !hasSelection;
  elements.lookup.disabled = unavailable || !hasSelection;
  elements.lookupTarget.disabled = unavailable || !hasSelection;
  elements.ambient.disabled = state.failed;
  elements.ambient.setAttribute("aria-checked", String(state.ambient));
}

function updateHint() {
  if (state.selected === null) {
    elements.selectionHint.textContent = "Click a node to see its routing table.";
  } else if (state.results.length > 0) {
    elements.selectionHint.textContent = "The closest nodes to the target are ringed in pink.";
  } else {
    elements.selectionHint.textContent = `Arcs show Node ${labelForKey(state.selected)}’s buckets; chords, its contacts.`;
  }
}

function updateCenter() {
  const node = nodeByKey(state.selected);

  if (state.targetId) {
    ring.setCenter(shortId(state.targetId), `${state.results.length} closest found`);
  } else if (node) {
    ring.setCenter(`Node ${node.label}`, shortId(node.id));
  } else {
    ring.setCenter(String(state.snapshot.count), state.snapshot.count === 1 ? "node" : "nodes");
  }
}

function updateSelection() {
  ring.updateSelection({ selected: state.selected, results: state.results });
  ring.setTarget(state.targetId);
  updateHint();
  updateCenter();
}

function updateInspectorVisibility() {
  const hasSelection = state.selected !== null;
  elements.inspectorEmpty.hidden = hasSelection;
  elements.inspectorContent.hidden = !hasSelection;
}

function clearLookup() {
  state.targetId = null;
  state.results = [];
  elements.lookupResult.hidden = true;
  elements.lookupResult.replaceChildren();
}

function closeInspector() {
  state.selected = null;
  state.inspectionSequence += 1;
  state.knownContacts = null;
  state.bucketSignatures = new Map();
  window.clearTimeout(state.inspectionTimer);
  clearLookup();
  ring.setRoutes(null, []);
  ring.highlight();
  updateInspectorVisibility();
  updateSelection();
  renderTargetOptions();
  updateControls();
}

function applySnapshot(snapshot) {
  state.snapshot = snapshot;
  elements.nodeCount.textContent = String(snapshot.count);
  ring.render(snapshot);

  if (state.selected !== null && !nodeByKey(state.selected)) {
    closeInspector();
  }

  renderTargetOptions();
  renderNodePicker();
  updateInspectorVisibility();
  updateSelection();
  updateControls();
}

function renderNodePicker() {
  elements.nodePicker.replaceChildren();

  for (const node of [...state.snapshot.nodes].sort((left, right) => left.key - right.key)) {
    const button = element("button", "picker-node");
    button.type = "button";
    button.title = node.id;
    button.append(element("strong", "", node.label), element("code", "", node.short_id));
    button.addEventListener("click", () => selectNode(node.key));
    button.addEventListener("mouseenter", () => ring.highlight({ key: node.key }));
    button.addEventListener("mouseleave", () => ring.highlight());
    elements.nodePicker.append(button);
  }
}

function renderTargetOptions() {
  const previous = elements.lookupTarget.value;
  const options = state.snapshot.nodes
    .filter((node) => node.key !== state.selected)
    .map((node) => ({ value: String(node.key), label: `Node ${node.label} · ${node.short_id}` }));
  options.push({ value: "random", label: "A random identifier" });
  elements.lookupTarget.replaceChildren();

  for (const option of options) {
    const optionElement = element("option", "", option.label);
    optionElement.value = option.value;
    elements.lookupTarget.append(optionElement);
  }

  if (options.some((option) => option.value === previous)) {
    elements.lookupTarget.value = previous;
  }
}

function renderInspectorHeader() {
  const node = nodeByKey(state.selected);
  if (!node) return;
  elements.inspectorNodeLabel.textContent = node.label;
  elements.inspectorNodeId.textContent = groupedId(node.id);
  elements.inspectorNodeId.title = node.id;
}

function renderInspectorPlaceholder() {
  renderInspectorHeader();
  for (const stat of [elements.statContacts, elements.statBuckets, elements.statWaiting]) stat.textContent = "–";
  elements.kNote.textContent = "";
  elements.routingTable.replaceChildren(element("p", "routing-empty", "Reading the routing table…"));
}

function linkToRing(target, key) {
  target.addEventListener("mouseenter", () => ring.highlight({ key }));
  target.addEventListener("mouseleave", () => ring.highlight());
}

function contactChip(contact, { waiting = false, fresh = false } = {}) {
  const chip = element("span", "contact-chip");
  chip.classList.toggle("is-offline", !contact.online);
  chip.classList.toggle("is-stale", contact.stale);
  chip.classList.toggle("is-waiting", waiting);
  chip.classList.toggle("is-new", fresh);
  const health = contact.stale ? " · stale" : contact.failures > 0 ? ` · ${contact.failures} failed` : "";
  chip.title = `Node ${contact.label} · ${contact.id}${contact.online ? "" : " · stopped"}${health}${waiting ? " · in the replacement cache" : ""}`;
  chip.append(
    element("strong", "", contact.label),
    contact.stale ? element("span", "chip-flag", "stale") : element("code", "", contact.short_id.slice(0, 4)),
  );
  if (contact.key !== null) linkToRing(chip, contact.key);
  return chip;
}

function bucketShare(index) {
  return index === 0 ? "½ of the ring" : `1/${2 ** (index + 1)}`;
}

function renderInspection(inspection) {
  renderInspectorHeader();
  elements.statContacts.textContent = String(inspection.contact_count);
  elements.statBuckets.textContent = String(inspection.buckets.length);
  elements.statWaiting.textContent = String(inspection.replacement_count);
  elements.kNote.textContent = `up to k = ${inspection.k} each`;

  const previous = state.knownContacts;
  const known = new Set();
  const signatures = new Map();
  const rows = [];

  for (const bucket of inspection.buckets) {
    const signature = JSON.stringify(bucket, (key, value) => (key === "last_seen" ? undefined : value));
    const row = element("div", "bucket-row");
    row.dataset.index = String(bucket.index);
    row.style.setProperty("--bucket", `var(--bucket-${Math.min(bucket.index, 5)})`);
    if (state.bucketSignatures.has(bucket.index) && state.bucketSignatures.get(bucket.index) !== signature) {
      row.classList.add("is-updated");
    }
    signatures.set(bucket.index, signature);

    const heading = element("div", "bucket-heading");
    heading.append(element("span", "bucket-index", `#${bucket.index}`), element("span", "bucket-share", bucketShare(bucket.index)));

    const slots = element("div", "bucket-slots");
    for (const contact of bucket.contacts) {
      known.add(contact.id);
      slots.append(contactChip(contact, { fresh: previous !== null && !previous.has(contact.id) }));
    }
    for (let index = bucket.contacts.length; index < inspection.k; index += 1) {
      slots.append(element("span", "slot-empty"));
    }

    row.append(heading, slots);

    if (bucket.replacements.length > 0) {
      const waiting = element("div", "bucket-waiting");
      waiting.append(element("span", "", "waiting"));
      for (const contact of bucket.replacements) waiting.append(contactChip(contact, { waiting: true }));
      row.append(waiting);
    }

    row.addEventListener("mouseenter", () => ring.highlight({ index: bucket.index }));
    row.addEventListener("mouseleave", () => ring.highlight());
    rows.push(row);
  }

  if (rows.length === 0) {
    rows.push(element("p", "routing-empty", "No contacts yet. Add a node to give it some."));
  }

  elements.routingTable.replaceChildren(...rows);
  state.knownContacts = known;
  state.bucketSignatures = signatures;
  ring.setRoutes(inspection.node.id, inspection.buckets);
}

async function callNetwork(request) {
  const response = await state.popcorn.tryCall("kadex_network", request, { timeoutMs: 15_000 });
  if (!response.ok) {
    throw new Error(response.error?.message ?? "The VM request failed.");
  }
  if (!response.data?.ok) {
    throw new Error(response.data?.error ?? "Kadex rejected the request.");
  }
  return response.data;
}

async function refreshInspection({ quiet = true } = {}) {
  const key = state.selected;
  if (key === null || !state.popcorn || state.failed) return;
  const sequence = ++state.inspectionSequence;

  try {
    const payload = await callNetwork(["inspect", key]);
    if (sequence !== state.inspectionSequence || key !== state.selected) return;
    renderInspection(payload.inspection);
  } catch (error) {
    if (!quiet && sequence === state.inspectionSequence) setStatus(error.message, true);
  }
}

function scheduleInspection(event) {
  if (state.selected === null) return;
  if (event.from !== state.selected && event.to !== state.selected) return;
  window.clearTimeout(state.inspectionTimer);
  state.inspectionTimer = window.setTimeout(() => refreshInspection(), 160);
}

function messageDetail(event) {
  if (event.kind === "FIND_NODE" && event.target_id) return `→ ${shortId(event.target_id, 6)}`;
  if (event.kind === "NODES") return `${event.contact_count} contact${event.contact_count === 1 ? "" : "s"}`;
  return "";
}

function addToFeed(event) {
  const item = element("li", `feed-item kind-${messageFamily(event.kind)}`);
  item.classList.toggle("is-reply", isReply(event.kind));
  item.classList.toggle("is-lost", !nodeByKey(event.to));
  item.append(
    element("span", "feed-kind", event.kind.toLowerCase()),
    element("span", "feed-route", `${labelForKey(event.from)} → ${labelForKey(event.to)}`),
  );
  const detail = messageDetail(event);
  if (detail) item.append(element("span", "feed-detail", detail));
  elements.feed.prepend(item);

  while (elements.feed.childElementCount > FEED_SIZE) {
    elements.feed.lastElementChild.remove();
  }
}

function playMessage(event, generation) {
  if (generation !== state.generation) return;
  ring.showMessage(event);
  addToFeed(event);
  state.messageCount += 1;
  state.recent.push(performance.now());
  elements.messageCount.textContent = state.messageCount.toLocaleString("en");
  scheduleInspection(event);
}

function handleProtocolEvent(event) {
  if (event?.type !== "message") return;
  const now = performance.now();
  const backlog = state.playbackEnd - now;
  const gap = backlog > 1_600 ? 20 : backlog > 800 ? 45 : MESSAGE_GAP_MS;
  const at = Math.max(now + MESSAGE_DELAY_MS, state.playbackEnd + gap);
  const generation = state.generation;
  state.playbackEnd = at;
  window.setTimeout(() => playMessage(event, generation), at - now);
}

function resetPlayback() {
  state.generation += 1;
  state.playbackEnd = 0;
  ring.clearMessages();
}

async function selectNode(key) {
  if (key === state.selected) {
    await refreshInspection({ quiet: false });
    return;
  }

  state.selected = key;
  state.knownContacts = null;
  state.bucketSignatures = new Map();
  clearLookup();
  ring.setRoutes(null, []);
  renderTargetOptions();
  updateInspectorVisibility();
  updateSelection();
  updateControls();
  renderInspectorPlaceholder();
  await refreshInspection({ quiet: false });
}

async function runAction(pendingMessage, action) {
  if (state.busy || state.failed) return;
  setBusy(true);
  setStatus(pendingMessage);

  try {
    await action();
  } catch (error) {
    setStatus(error.message, true);
  } finally {
    setBusy(false);
  }
}

async function joinNode() {
  const payload = await callNetwork(["add_node"]);
  applySnapshot(payload.snapshot);
  const through = payload.bootstrap ? ` through Node ${labelForKey(payload.bootstrap)}` : "";
  setStatus(`Node ${payload.node.label} joined${through}.`);
  return payload;
}

async function buildNetwork(count) {
  resetPlayback();
  closeInspector();
  ring.clear();
  elements.feed.replaceChildren();
  applySnapshot((await callNetwork(["reset", 0])).snapshot);

  for (let index = 0; index < count; index += 1) {
    await joinNode();
    if (index < count - 1 && !reducedMotion) await sleep(JOIN_PAUSE_MS);
  }

  setStatus(`${count} Kadex nodes joined. Pick one to see its routing table.`);
}

function addNode() {
  return runAction("Starting a node…", async () => {
    await joinNode();
    await refreshInspection();
  });
}

function removeNode() {
  const key = state.selected;
  if (key === null) return;
  const label = labelForKey(key);

  return runAction(`Stopping Node ${label}…`, async () => {
    const payload = await callNetwork(["remove_node", key]);
    applySnapshot(payload.snapshot);
    setStatus(`Node ${label} stopped. Peers mark it stale once requests to it fail, and replace it when a new contact needs its slot.`);
  });
}

function resetNetwork() {
  return runAction("Starting a fresh network…", () => buildNetwork(INITIAL_NODES));
}

function renderLookupResult(payload) {
  const count = payload.contacts.length;
  elements.lookupResult.hidden = false;
  elements.lookupResult.replaceChildren(
    element("p", "lookup-summary", count === 0 ? "No peers answered." : `${count} closest to ${shortId(payload.target_id)}`),
  );

  const list = element("ol", "lookup-list");
  for (const contact of payload.contacts) {
    const item = element("li");
    item.append(
      element("strong", "", contact.label),
      element("code", "", contact.short_id),
      element("span", "lookup-prefix", `${contact.prefix} shared bit${contact.prefix === 1 ? "" : "s"}`),
    );
    item.title = `${contact.id}\nXOR distance ${contact.distance}`;
    if (contact.key !== null) linkToRing(item, contact.key);
    list.append(item);
  }
  elements.lookupResult.append(list);
}

function lookup(event) {
  event.preventDefault();
  const source = state.selected;
  if (source === null) return;
  const choice = elements.lookupTarget.value;
  const targetNode = choice === "random" ? null : nodeByKey(Number(choice));
  const target = targetNode ? targetNode.key : randomId();

  return runAction("Running an iterative FIND_NODE lookup…", async () => {
    const payload = await callNetwork(["lookup", source, target]);
    state.targetId = payload.target_id;
    state.results = payload.contacts.map((contact) => contact.key).filter(Number.isInteger);
    applySnapshot(payload.snapshot);
    renderLookupResult(payload);
    await refreshInspection();
    setStatus(`Lookup complete: Node ${labelForKey(source)} found ${payload.contacts.length} nodes closest to ${shortId(payload.target_id)}.`);
  });
}

async function ambientTick() {
  if (!state.ambient || !state.ready || state.failed || state.busy || state.ambientInFlight) return;
  if (document.visibilityState !== "visible" || state.playbackEnd - performance.now() > 600) return;
  const nodes = state.snapshot.nodes;
  if (nodes.length < 2) return;

  state.ambientInFlight = true;
  try {
    const source = nodes[Math.floor(Math.random() * nodes.length)];
    await callNetwork(["lookup", source.key, randomId()]);
  } catch {
    // Background traffic is best effort: a node may stop mid-lookup.
  } finally {
    state.ambientInFlight = false;
  }
}

function toggleAmbient() {
  state.ambient = !state.ambient;
  updateControls();
  if (state.ambient) ambientTick();
}

function updateRate() {
  const now = performance.now();
  state.recent = state.recent.filter((time) => now - time < 4_000);
  elements.messageRate.textContent = (state.recent.length / 4).toFixed(1);
}

async function boot() {
  setBusy(true);

  try {
    if (!window.crossOriginIsolated) {
      throw new Error("Cross-origin isolation is required. Serve the site with the included Popcorn headers.");
    }

    state.popcorn = await Popcorn.init({ onEvent: handleProtocolEvent });
    elements.bootMessage.hidden = true;
    setVmStatus("busy", "Joining nodes");
    await buildNetwork(INITIAL_NODES);
    state.ready = true;
  } catch (error) {
    state.failed = true;
    setVmStatus("error", "VM unavailable");
    setStatus(error.message, true);
    elements.bootMessage.hidden = false;
    elements.bootMessage.querySelector("strong").textContent = "Couldn’t start the VM";
    elements.bootMessage.querySelector("span:last-child").textContent = error.message;
    elements.bootMessage.querySelector(".loader").hidden = true;
  } finally {
    setBusy(false);
  }
}

elements.addNode.addEventListener("click", addNode);
elements.removeNode.addEventListener("click", removeNode);
elements.reset.addEventListener("click", resetNetwork);
elements.ambient.addEventListener("click", toggleAmbient);
elements.closeInspector.addEventListener("click", closeInspector);
elements.lookupForm.addEventListener("submit", lookup);
elements.lookupTarget.addEventListener("change", () => {
  clearLookup();
  updateSelection();
});
document.addEventListener("keydown", (event) => {
  if (event.key === "Escape" && state.selected !== null) closeInspector();
});

window.setInterval(ambientTick, AMBIENT_INTERVAL_MS);
window.setInterval(updateRate, 500);
window.setInterval(() => {
  if (state.selected !== null && document.visibilityState === "visible") refreshInspection();
}, 2_000);

updateControls();
boot();
