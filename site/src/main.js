import { createStore, describeCopies, describeResult, liveKeysByNode } from "./store.js";
import { Popcorn } from "@swmansion/popcorn";
import { createRing, idFraction, nodePrefixes, messageFamily, isReply, shortId } from "./ring.js";

const INITIAL_NODES = 5;
const JOIN_STAGGER_MS = 450;
const LOG_SIZE = 6;

const byId = (id) => document.getElementById(id);
const elements = {
  addNode: byId("add-node"),
  removeNode: byId("remove-node"),
  reset: byId("reset"),
  nodeCount: byId("node-count"),
  toggleSettings: byId("toggle-settings"),
  settingsPanel: byId("cluster-settings"),
  settingsNote: byId("settings-note"),
  bootMessage: byId("boot-message"),
  log: byId("log"),
  announcement: byId("announcement"),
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

const settings = [
  ["k", "K", byId("cluster-k")],
  ["ttl_seconds", "TTL", byId("cluster-ttl")],
  ["refresh_ms", "Refresh", byId("cluster-refresh")],
  ["check_ms", "Check after", byId("cluster-check-after")],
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
  startedAt: performance.now(),
  inspectionSequence: 0,
  inspectionFrame: null,
  knownContacts: null,
  bucketSignatures: new Map(),
};

const ring = createRing(byId("ring"), { onSelect: selectNode });
const store = createStore({ run: runStore, focus: closeInspector });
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
  store.disable(unavailable || !state.snapshot.nodes.some((node) => !node.joining));
}

function updateSettings() {
  const changes = [];
  for (const [key, label, select] of settings) {
    const active = String(state.snapshot[key]);
    if (select.value !== active) {
      const current = [...select.options].find((option) => option.value === active);
      changes.push(`${label} ${current.textContent}`);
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
  if (highlighted.dataset.request) pairRows(highlighted.dataset.request, false);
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
    if (target.dataset.request) pairRows(target.dataset.request, true);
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
    for (let index = bucket.contacts.length; index < inspection.k; index += 1) {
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
    if (!quiet && sequence === state.inspectionSequence) logResult(error.message, true);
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

function messageDetail(event) {
  if (event.target_id) return `target ${shortId(event.target_id, 6)}`;
  if (event.kind === "NODES") return `${event.contact_count} contact${event.contact_count === 1 ? "" : "s"}`;
  return "";
}

function stamp() {
  const seconds = (performance.now() - state.startedAt) / 1_000;
  const minutes = Math.floor(seconds / 60);
  return `${String(minutes).padStart(2, "0")}:${(seconds % 60).toFixed(3).padStart(6, "0")}`;
}

function appendLog(row) {
  elements.log.prepend(row);
  if (elements.log.childElementCount > LOG_SIZE) {
    // A burst of maintenance packets can fill the feed in under a second.
    let oldest = elements.log.lastElementChild;
    if (Number(oldest.dataset.keepUntil) > performance.now()) oldest = oldest.previousElementSibling;
    if (oldest === highlighted) clearHighlight();
    oldest.remove();
  }
}

function logSystem(text, extra) {
  const row = element("li", "log-row log-system");
  if (extra) row.classList.add(extra);
  row.title = text;
  row.append(element("time", "log-time", stamp()), element("span", "log-text", text));
  appendLog(row);
  return row;
}

function logResult(text, isError = false) {
  elements.log.querySelector("[data-keep-until]")?.removeAttribute("data-keep-until");
  const row = logSystem(text, isError ? "is-error" : "is-result");
  row.dataset.keepUntil = String(performance.now() + 5_000);
  elements.announcement.textContent = text;
}

function pairRows(requestId, on) {
  for (const row of elements.log.querySelectorAll(`[data-request="${requestId}"]`)) {
    row.classList.toggle("is-paired", on);
  }
}

function logMessage(event) {
  const row = element("li", `log-row kind-${messageFamily(event.kind)}`);
  row.classList.toggle("is-reply", isReply(event.kind));
  row.title = `${event.kind} from Node ${labelForKey(event.from)} to Node ${labelForKey(event.to)}, ${event.latency} ms in flight`;
  if (messageDetail(event)) row.title += ` · ${messageDetail(event)}`;
  const route = element("button", "log-route", `${labelForKey(event.from)} → ${labelForKey(event.to)}`);
  route.type = "button";
  route.setAttribute("aria-label", `Highlight ${row.title}`);
  row.append(
    element("time", "log-time", stamp()),
    element("span", "log-kind", event.kind.toLowerCase()),
    route,
    element("span", "log-detail", messageDetail(event)),
    element("span", "log-latency", `${event.latency} ms`),
  );

  if (event.request_id) row.dataset.request = event.request_id;
  linkToRing(row, { keys: [event.from, event.to] });
  appendLog(row);
}

function handleMessage(event) {
  ring.showMessage(event);
  logMessage(event);
}

function handleTimeout(event) {
  const row = elements.log.querySelector(`[data-request="${event.request_id}"]:not(.is-reply)`);
  if (!row) {
    logSystem(`Node ${labelForKey(event.key)} timed out after ${event.duration} ms`, "is-lost");
    return;
  }
  row.querySelector("time").textContent = stamp();
  row.classList.add("is-lost");
  row.querySelector(".log-latency").textContent = "timeout";
  row.title += ` · timed out after ${event.duration} ms`;
  appendLog(row);
}

function handleLookup(event) {
  const queries = event.queries === 1 ? "1 query" : `${event.queries} queries`;
  const reason = event.reason === "refresh" ? "Bucket refresh" : "Join lookup";
  logSystem(`${reason} · Node ${labelForKey(event.key)} · ${queries} · ${event.duration} ms`);
  scheduleInspection(event.key);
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
  if (error) return logResult(error, true);
  const through = bootstrap ? ` through Node ${labelForKey(bootstrap)}` : "";
  logSystem(`Node ${labelForKey(node.key)} ${change}${through}`);
}

function handleProtocolEvent(event) {
  if (event?.type === "operation") {
    elements.announcement.textContent = `${event.action.toUpperCase()} via Node ${labelForKey(event.key)} in progress`;
    store.start(event);
    ring.showOperation(event.key);
    closeInspector();
  }
  if (event?.type === "entry") {
    store.entry(event);
    updateSelection();
  }
  if (event?.type === "message") handleMessage(event);
  if (event?.type === "timeout") handleTimeout(event);
  if (event?.type === "lookup") handleLookup(event);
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
    logResult(error.message, true);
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
  elements.log.replaceChildren();
  elements.announcement.textContent = "";
  state.startedAt = performance.now();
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
    logResult(error.message, true);
  } finally {
    state.adding = false;
    updateControls();
    restoreFocus(focused === elements.addNode && elements.addNode.disabled ? elements.reset : focused);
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

function resetNetwork() {
  return runAction(() => buildNetwork(INITIAL_NODES));
}

function runStore(action, name, value) {
  return runAction(async () => {
    const request = action === "put" ? [action, name, value] : [action, name];
    const result = await callNetwork(request);
    const summary = describeResult(action, name, result);
    const route = `${action.toUpperCase()} via Node ${labelForKey(result.source)}`;
    logResult(`${route} · ${summary}`, Boolean(result.conflict));
  });
}

async function boot() {
  setBusy(true);

  try {
    if (!window.crossOriginIsolated) {
      throw new Error("Cross-origin isolation is required. Serve the site with the included Popcorn headers.");
    }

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
for (const [, , select] of settings) select.addEventListener("change", updateSettings);
elements.toggleSettings.addEventListener("click", () => setSettingsOpen(!settingsOpen()));
for (const event of ["pointerdown", "focusin"]) {
  document.addEventListener(event, ({ target }) => {
    if (settingsOpen() && !elements.toggleSettings.contains(target) && !elements.settingsPanel.contains(target)) {
      setSettingsOpen(false);
    }
  });
}
window.matchMedia("(max-width: 800px)").addEventListener("change", () => setSettingsOpen(false));
elements.removeNode.addEventListener("click", removeNode);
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
