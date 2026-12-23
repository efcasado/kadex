import { createStore, describeCopies, liveKeysByNode } from "./store.js";
import { element } from "./dom.js";
import { createEventLog } from "./events.js";
import { Popcorn } from "@swmansion/popcorn";
import { enableIsolation } from "./pages.js";
import { createRing, idFraction, nodePrefixes, shortId } from "./ring.js";

const INITIAL_NODES = 5;
const JOIN_STAGGER_MS = 450;

const byId = (id) => document.getElementById(id);
const elements = {
  addNode: byId("add-node"),
  removeNode: byId("remove-node"),
  stopNode: byId("stop-node"),
  reset: byId("reset"),
  nodeCount: byId("node-count"),
  toggleSettings: byId("toggle-settings"),
  settingsPanel: byId("cluster-settings"),
  settingsNote: byId("settings-note"),
  bootMessage: byId("boot-message"),
  nodeKeys: byId("node-keys"),
  inspector: byId("inspector"),
  closeInspector: byId("close-inspector"),
  copyId: byId("copy-id"),
  copyStatus: byId("copy-status"),
  fullId: byId("full-id"),
  statContacts: byId("stat-contacts"),
  inspectorId: byId("inspector-id"),
  routingTable: byId("routing-table"),
};

const bucketSize = byId("cluster-k");
const replicas = byId("cluster-replicas");
const settings = [
  ["k", "K", bucketSize],
  ["replication_factor", "Replicas", replicas],
  ["refresh_ms", "Refresh", byId("cluster-refresh")],
  ["repair_ms", "Repair", byId("cluster-repair")],
  ["check_ms", "Check after", byId("cluster-check-after")],
  ["stale_after", "Stale after", byId("cluster-stale-after")],
  ["latency_ms", "Latency", byId("cluster-latency")],
];

const state = {
  popcorn: null,
  snapshot: { nodes: [], count: 0, max_nodes: 0 },
  selected: null,
  identities: [],
  labels: new Map(),
  busy: true,
  ready: false,
  failed: false,
  adding: false,
  inspectionSequence: 0,
  inspectionFrame: null,
  knownContacts: null,
  bucketSignatures: new Map(),
};

const ring = createRing(byId("ring"), { onSelect: selectNode });
const store = createStore({ run: runStore, focus: closeInspector });
const events = createEventLog({
  list: byId("log"),
  announcement: byId("announcement"),
  labelForKey,
  linkToRing,
  clearHighlight,
});
const sleep = (ms) => new Promise((resolve) => window.setTimeout(resolve, ms));

function nodeByKey(key) {
  return state.snapshot.nodes.find((node) => node.key === key);
}

function labelForKey(key) {
  return state.labels.get(key);
}

function setBusy(busy) {
  state.busy = busy;
  updateControls();
}

function updateControls() {
  const hasSelection = state.selected !== null;
  const unavailable = state.busy || state.failed || !state.ready;
  const full = state.snapshot.count >= state.snapshot.max_nodes;
  elements.addNode.disabled = unavailable || state.adding || full;
  elements.addNode.title = full && state.ready ? "Stop a node to add another" : "";
  elements.reset.disabled = unavailable;
  for (const [, , select] of settings) select.disabled = unavailable;
  elements.removeNode.disabled = unavailable || !hasSelection;
  const noneReady = !state.snapshot.nodes.some((node) => !node.joining);
  elements.stopNode.disabled = unavailable || noneReady;
  store.disable(unavailable || noneReady);
}

function setRange(select, max) {
  const value = Math.min(Number(select.value), max);
  select.replaceChildren(...Array.from({ length: max }, (_, i) => new Option(i + 1)));
  select.value = String(value);
}

function updateSettings() {
  const changes = [];
  for (const [key, label, select] of settings) {
    const active = String(state.snapshot[key]);
    if (select.value !== active) {
      const current = [...select.options].find((option) => option.value === active);
      changes.push(`${label} ${current?.textContent ?? active}`);
    }
  }
  elements.reset.classList.toggle("is-pending", changes.length > 0);
  elements.toggleSettings.classList.toggle("is-pending", changes.length > 0);
  elements.settingsNote.textContent = changes.length
    ? `Active ${changes.join(" · ")}. Reset to apply changes and clear data.`
    : "";
}

function updateSelection() {
  const node = nodeByKey(state.selected);
  const record = store.active;
  ring.updateSelection(state.selected);
  const keys = liveKeysByNode(store.records);
  ring.setData(record, keys);
  renderNodeKeys();
  if (node) {
    const count = keys.get(node.key)?.length ?? 0;
    ring.setCenter(`Node ${labelForKey(node.key)}`, node.joining ? "Joining…" : `${count} ${count === 1 ? "key" : "keys"}`);
  } else if (record) {
    const letters = Array.from(record.name);
    const title = letters.length > 10 ? letters.slice(0, 9).join("") + "…" : record.name;
    ring.setCenter(title, describeCopies(record));
  } else if (state.snapshot.count) {
    const count = state.snapshot.count;
    ring.setCenter(count === 1 ? "1 node" : `${count} nodes`, "Select a node to inspect");
  } else {
    ring.setCenter("No nodes", "Add a node to start");
  }
}

function renderNodeKeys() {
  elements.inspector.hidden = state.selected === null;
  if (state.selected === null) return;

  const chips = [];
  for (const record of store.records) {
    const kind = record.holders.get(state.selected);
    if (!kind) continue;
    const label = kind === "value" ? record.name : `${record.name} · deleted`;
    const chip = element("button", `node-key ${kind}`, label);
    chip.type = "button";
    chip.title = `Select ${record.name} for Get`;
    chip.addEventListener("click", () => store.selectKey(record));
    chips.push(chip);
  }
  elements.nodeKeys.replaceChildren(...chips);
}

function closeInspector() {
  state.selected = null;
  state.inspectionSequence += 1;
  state.knownContacts = null;
  state.bucketSignatures = new Map();
  ring.setRoutes(null, []);
  clearHighlight();
  updateSelection();
  updateControls();
}

function applySnapshot(snapshot) {
  state.snapshot = snapshot;
  elements.nodeCount.textContent = String(snapshot.count);
  ring.render(snapshot);

  if (state.selected !== null && !nodeByKey(state.selected)) {
    closeInspector();
  }

  updateSelection();
  updateControls();
}

function renderInspectorHeader() {
  const node = nodeByKey(state.selected);
  if (!node) return;
  elements.inspectorId.textContent = `${shortId(node.id)}…`;
  elements.inspectorId.title = node.id;
  elements.inspector.dataset.side = idFraction(node.id) < 0.5 ? "right" : "left";
}

let copyTimer;

function clearCopyFeedback() {
  window.clearTimeout(copyTimer);
  elements.copyId.classList.remove("is-copied");
  elements.copyStatus.textContent = "";
  elements.fullId.hidden = true;
}

async function copyNodeId() {
  const node = nodeByKey(state.selected);
  if (!node) return;
  clearCopyFeedback();
  try {
    await navigator.clipboard.writeText(node.id);
    if (nodeByKey(state.selected)?.id !== node.id) return;
    elements.copyId.classList.add("is-copied");
    elements.copyStatus.textContent = "Node ID copied";
    copyTimer = window.setTimeout(clearCopyFeedback, 2000);
  } catch {
    if (nodeByKey(state.selected)?.id !== node.id) return;
    elements.fullId.value = node.id;
    elements.fullId.hidden = false;
    elements.fullId.select();
    elements.copyStatus.textContent = "Full node ID selected for manual copying";
  }
}

function renderInspectorPlaceholder() {
  clearCopyFeedback();
  renderInspectorHeader();
  elements.statContacts.textContent = "";
  elements.routingTable.replaceChildren(emptyRow("Reading the routing table…"));
}

function emptyRow(message) {
  const row = document.createElement("tr");
  const cell = element("td", "routing-empty", message);
  cell.colSpan = 2;
  row.append(cell);
  return row;
}

let highlighted = null;
let highlightTimer;

function clearHighlight() {
  if (!highlighted) return;
  window.clearTimeout(highlightTimer);
  if (highlighted.dataset.request) events.pair(highlighted.dataset.request, false);
  highlighted.classList.remove("is-highlighted");
  highlighted = null;
  ring.highlight();
}

// Each preview also works on tap or keyboard activation. A timed preview
// lets touch users see the ring without holding a finger on the screen.
function linkToRing(target, selection) {
  function show() {
    clearHighlight();
    highlighted = target;
    target.classList.add("is-highlighted");
    if (target.dataset.request) events.pair(target.dataset.request, true);
    ring.highlight(selection);
  }
  target.addEventListener("pointerenter", (event) => {
    if (event.pointerType === "mouse") show();
  });
  target.addEventListener("pointerleave", (event) => {
    if (event.pointerType === "mouse" && highlighted === target) clearHighlight();
  });
  target.addEventListener("click", (event) => {
    event.stopPropagation();
    show();
    highlightTimer = window.setTimeout(clearHighlight, 2000);
  });
}

function contactChip(contact, { waiting = false, fresh = false } = {}) {
  const chip = element(contact.online ? "button" : "span", "contact-chip");
  const label = labelForKey(contact.key);
  chip.classList.toggle("is-offline", !contact.online);
  chip.classList.toggle("is-stale", contact.stale);
  chip.classList.toggle("is-waiting", waiting);
  chip.classList.toggle("is-new", fresh);
  const health = contact.stale ? " · stale" : contact.failures > 0 ? ` · ${contact.failures} failed` : "";
  chip.title = `Node ${label} · ${contact.id}${contact.online ? "" : " · stopped"}${health}${waiting ? " · in the replacement cache" : ""}`;
  chip.append(element("strong", "", label));
  if (contact.stale || contact.failures > 0) {
    chip.append(element("span", "chip-flag", contact.stale ? "!" : String(contact.failures)));
  }
  if (contact.online) {
    chip.type = "button";
    chip.dataset.contact = contact.key;
    chip.setAttribute("aria-label", `Highlight node ${label}${health}`);
    linkToRing(chip, { key: contact.key });
  }
  return chip;
}

function bucketShare(index) {
  return index === 0 ? "½" : `1/${2 ** (index + 1)}`;
}

function renderInspection(inspection) {
  renderInspectorHeader();
  elements.statContacts.textContent = String(inspection.contact_count);
  elements.statContacts.title = `Up to ${inspection.k} per bucket · ${inspection.replacement_count} waiting`;

  const previous = state.knownContacts;
  const known = new Set();
  const signatures = new Map();
  const rows = [];

  for (const bucket of inspection.buckets) {
    const signature = JSON.stringify(bucket);
    const row = element("tr", "bucket-row");
    row.dataset.index = String(bucket.index);
    row.style.setProperty("--bucket", `var(--bucket-${Math.min(bucket.index, 5)})`);
    if (state.bucketSignatures.has(bucket.index) && state.bucketSignatures.get(bucket.index) !== signature) {
      row.classList.add("is-updated");
    }
    signatures.set(bucket.index, signature);

    const heading = element("th", "bucket-heading");
    heading.scope = "row";
    const bucketButton = element("button", "bucket-index", `#${bucket.index}`);
    bucketButton.type = "button";
    bucketButton.setAttribute("aria-label", `Highlight bucket ${bucket.index}, ${bucketShare(bucket.index)} of the ring`);
    bucketButton.append(element("span", "bucket-share", bucketShare(bucket.index)));
    heading.append(bucketButton);

    const slots = element("div", "bucket-slots");
    for (const contact of bucket.contacts) {
      known.add(contact.id);
      slots.append(contactChip(contact, { fresh: previous !== null && !previous.has(contact.id) }));
    }
    // Pad the first row only, even when a bucket can hold many more contacts.
    const placeholders = Math.min(inspection.k, 4);
    for (let index = bucket.contacts.length; index < placeholders; index += 1) {
      slots.append(element("span", "slot-empty"));
    }

    const cell = document.createElement("td");
    cell.append(slots);
    row.append(heading, cell);

    if (bucket.replacements.length > 0) {
      const waiting = element("div", "bucket-waiting");
      waiting.append(element("span", "", "waiting"));
      for (const contact of bucket.replacements) waiting.append(contactChip(contact, { waiting: true }));
      cell.append(waiting);
    }

    linkToRing(row, { index: bucket.index });
    rows.push(row);
  }

  if (rows.length === 0) {
    rows.push(emptyRow("No contacts yet."));
  }

  const table = elements.routingTable;
  const focus = document.activeElement;
  const bucket = focus.closest(".bucket-row")?.dataset.index;
  if (table.contains(highlighted)) clearHighlight();
  table.replaceChildren(...rows);
  if (bucket !== undefined) {
    const contact = table.querySelector(`[data-contact="${focus.dataset.contact}"]`);
    const heading = table.querySelector(`[data-index="${bucket}"] .bucket-index`);
    (contact ?? heading ?? elements.closeInspector).focus({ preventScroll: true });
  }
  state.knownContacts = known;
  state.bucketSignatures = signatures;
  ring.setRoutes(inspection.node.id, inspection.buckets);
}

async function callNetwork(request) {
  const timeoutMs = (state.snapshot.operation_timeout_ms ?? 15_000) + 3_000;
  const response = await state.popcorn.tryCall("kadex_network", request, { timeoutMs });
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
    if (!quiet && sequence === state.inspectionSequence) events.error(error.message, key);
  }
}

function scheduleInspection(key) {
  if (key !== state.selected || state.inspectionFrame !== null) return;
  // A single replacement can emit both a removal and a promotion.
  state.inspectionFrame = window.requestAnimationFrame(() => {
    state.inspectionFrame = null;
    refreshInspection();
  });
}

function handleNodeEvent({ change, node, bootstrap, error }) {
  // Stopped contacts can still appear in routing tables, packets and timeouts.
  if (change === "started") {
    state.identities.push({ key: node.key, id: node.id });
    state.labels = nodePrefixes(state.identities, 4);
  }
  const nodes = state.snapshot.nodes.filter((other) => other.key !== node.key);
  if (change === "stopped") store.remove(node.key);
  else nodes.push(node);
  nodes.sort((left, right) => left.id.localeCompare(right.id));
  applySnapshot({ ...state.snapshot, nodes, count: nodes.length });
  events.node({ change, node, bootstrap, error });
}

function handleProtocolEvent(event) {
  if (event?.type === "operation") {
    events.start(event);
    store.start(event);
    ring.showOperation(event.key);
    closeInspector();
  }
  if (event?.type === "entry") {
    store.entry(event);
    updateSelection();
  }
  if (event?.type === "message") {
    ring.showMessage(event);
    events.message(event);
  }
  if (event?.type === "timeout") events.timeout(event);
  if (event?.type === "repair") {
    const name = store.nameOf(event.id);
    if (name) events.repair({ ...event, name });
  }
  if (event?.type === "lookup") {
    events.lookup(event);
    scheduleInspection(event.key);
  }
  if (event?.type === "routing") scheduleInspection(event.key);
  if (event?.type === "node") handleNodeEvent(event);
}

async function selectNode(key) {
  if (key === state.selected) {
    closeInspector();
    return;
  }

  state.selected = key;
  clearHighlight();
  state.knownContacts = null;
  state.bucketSignatures = new Map();
  ring.setRoutes(null, []);
  updateSelection();
  updateControls();
  renderInspectorPlaceholder();
  elements.closeInspector.focus({ preventScroll: true });
  await refreshInspection({ quiet: false });
  if (state.selected === key) elements.inspector.scrollIntoView({ block: "nearest" });
}

// Disabling the triggering control can move focus to the document. Leave
// focus alone if the user has already moved on while the VM was busy.
function restoreFocus(control) {
  const active = document.activeElement;
  // The hidden inspector can still own focus until the next layout.
  if (active === document.body || active.matches(":disabled") || active.closest("[hidden]")) {
    control?.focus();
  }
}

async function runAction(action, returnFocus = document.activeElement) {
  if (state.busy || state.failed) return;
  setBusy(true);

  try {
    await action();
  } catch (error) {
    events.error(error.message);
  } finally {
    setBusy(false);
    restoreFocus(returnFocus);
  }
}

async function buildNetwork(count) {
  const values = settings.map(([, , select]) => select.value === "off" ? "off" : Number(select.value));
  const { snapshot } = await callNetwork(["reset", 0, ...values]);
  closeInspector();
  ring.clear();
  state.identities = [];
  state.labels.clear();
  events.reset();
  store.reset();
  applySnapshot(snapshot);
  updateSettings();
  for (let index = 0; index < count; index += 1) {
    if (index > 0) await sleep(JOIN_STAGGER_MS);
    await callNetwork(["add_node"]);
  }
}

async function addNode() {
  // Only wait for the VM to accept the node. Its join finishes via events.
  const focused = document.activeElement;
  state.adding = true;
  updateControls();
  try {
    await callNetwork(["add_node"]);
  } catch (error) {
    events.error(error.message);
  } finally {
    state.adding = false;
    updateControls();
    restoreFocus(focused === elements.addNode && elements.addNode.disabled ? elements.stopNode : focused);
  }
}

function removeNode() {
  const key = state.selected;
  if (key === null) return;

  const nodes = state.snapshot.nodes;
  const index = nodes.findIndex((node) => node.key === key);
  const neighbor = nodes[index + 1] ?? nodes[index - 1];
  const next = neighbor ? byId("ring").querySelector(`.node[data-key="${neighbor.key}"]`) : elements.addNode;
  return runAction(async () => {
    await callNetwork(["remove_node", key]);
  }, next);
}

function stopRandomNode() {
  const nodes = state.snapshot.nodes.filter((node) => !node.joining);
  const { key } = nodes[Math.floor(Math.random() * nodes.length)];
  const next = nodes.length > 1 ? elements.stopNode : elements.addNode;
  return runAction(() => callNetwork(["remove_node", key]), next);
}

function resetNetwork() {
  const next = settingsOpen() ? elements.toggleSettings : elements.reset;
  setSettingsOpen(false);
  return runAction(() => buildNetwork(INITIAL_NODES), next);
}

function runStore(action, name, args) {
  return runAction(async () => {
    const result = await callNetwork([action, name, ...args]).catch((error) => ({ error: error.message }));
    events.finish(action, name, result);
  });
}

async function boot() {
  setBusy(true);

  try {
    if (!(await enableIsolation())) return;

    state.popcorn = await Popcorn.init({ onEvent: handleProtocolEvent });
    elements.bootMessage.hidden = true;
    await buildNetwork(INITIAL_NODES);
    state.ready = true;
  } catch (error) {
    state.failed = true;
    elements.bootMessage.hidden = false;
    elements.bootMessage.querySelector("strong").textContent = "Couldn’t start the VM";
    elements.bootMessage.querySelector("span:last-child").textContent = error.message;
    elements.bootMessage.querySelector(".loader").hidden = true;
  } finally {
    setBusy(false);
  }
}

function dismissInspector() {
  const node = byId("ring").querySelector(".node.is-selected");
  closeInspector();
  node?.focus();
}

function settingsOpen() {
  return elements.toggleSettings.getAttribute("aria-expanded") === "true";
}

function setSettingsOpen(open) {
  elements.toggleSettings.setAttribute("aria-expanded", String(open));
}

elements.addNode.addEventListener("click", addNode);
setRange(bucketSize, 20);
setRange(replicas, Number(bucketSize.value));
bucketSize.addEventListener("change", () => setRange(replicas, Number(bucketSize.value)));
for (const [, , select] of settings) select.addEventListener("change", updateSettings);
elements.toggleSettings.addEventListener("click", () => setSettingsOpen(!settingsOpen()));
for (const event of ["pointerdown", "focusin"]) {
  document.addEventListener(event, ({ target }) => {
    if (settingsOpen() && !elements.toggleSettings.contains(target) && !elements.settingsPanel.contains(target)) {
      setSettingsOpen(false);
    }
  });
}
window.matchMedia("(max-width: 1100px)").addEventListener("change", () => setSettingsOpen(false));
elements.removeNode.addEventListener("click", removeNode);
elements.stopNode.addEventListener("click", stopRandomNode);
elements.reset.addEventListener("click", resetNetwork);
elements.closeInspector.addEventListener("click", dismissInspector);
elements.copyId.addEventListener("click", copyNodeId);
byId("ring").addEventListener("click", (event) => {
  if (state.selected !== null && !event.target.closest(".node")) dismissInspector();
});
document.addEventListener("keydown", (event) => {
  if (event.key !== "Escape") return;
  if (settingsOpen()) {
    setSettingsOpen(false);
    elements.toggleSettings.focus({ preventScroll: true });
  } else if (state.selected !== null) {
    dismissInspector();
  }
});

updateControls();
boot();
