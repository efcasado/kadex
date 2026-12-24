import { createStore, describeCopies, describeResult, heldKeys, liveKeysByNode, shortName } from "./store.js";
import { element } from "./dom.js";
import { createEventLog } from "./events.js";
import { createRequestTracker, isShown } from "./messages.js";
import { Popcorn } from "@swmansion/popcorn";
import { enableIsolation } from "./pages.js";
import { createRing, nodePrefixes, ringOf } from "./ring.js";
import { createToasts } from "./toasts.js";

const byId = (id) => document.getElementById(id);
const elements = {
  addNode: byId("add-node"),
  stopNode: byId("stop-node"),
  stopLabel: byId("stop-label"),
  reset: byId("reset"),
  toggleSettings: byId("toggle-settings"),
  settingsPanel: byId("cluster-settings"),
  settingsNote: byId("settings-note"),
  bootMessage: byId("boot-message"),
  routingSummary: byId("routing-summary"),
  focusLine: byId("focus-line"),
  focusTitle: byId("focus-title"),
  focusCaption: byId("focus-caption"),
  focusHint: byId("focus-hint"),
  focusKeys: byId("focus-keys"),
  copyId: byId("copy-id"),
  showRing: byId("show-ring"),
  messageScope: byId("message-scope"),
  copyStatus: byId("copy-status"),
  ringStatus: byId("ring-status"),
};

const bucketSize = byId("cluster-k");
const replicas = byId("cluster-replicas");
const settings = [
  ["k", "K", bucketSize],
  ["replication_factor", "Replicas", replicas],
  ["refresh_ms", "Refresh", byId("cluster-refresh")],
  ["repair_ms", "Repair", byId("cluster-repair")],
  ["stale_after", "Stale after", byId("cluster-stale-after")],
  ["latency_ms", "Latency", byId("cluster-latency")],
];

const state = {
  popcorn: null,
  snapshot: { nodes: [], count: 0, max_nodes: 0 },
  selected: null,
  // Whether the store's active key is in the center, and the node it was opened from.
  keyCentered: false,
  openedFrom: null,
  buckets: [],
  // The kind of message picked in the legend, or null for all.
  kind: null,
  identities: [],
  labels: new Map(),
  busy: true,
  ready: false,
  failed: false,
  adding: false,
  inspectionSequence: 0,
  inspectionFrame: null,
  copied: false,
};

const ring = createRing(byId("ring"), {
  onSelect: selectNode,
  onBand: (band, index) => linkToRing(band, { index }),
});
const store = createStore({ run: runStore });
const events = createEventLog({
  list: byId("log"),
  scroller: byId("log-scroller"),
  labelForKey,
  nameOf: store.nameOf,
  linkToRing,
  clearHighlight,
});
const toasts = createToasts({ list: byId("toasts"), announcement: byId("announcement") });
let withRequest = createRequestTracker();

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
  const noneReady = !state.snapshot.nodes.some((node) => !node.joining);
  elements.stopNode.disabled = unavailable || (noneReady && !hasSelection);
  elements.stopLabel.textContent = hasSelection ? `Stop ${labelForKey(state.selected)}` : "Stop node";
  elements.stopNode.title = hasSelection ? "Stop the selected node" : "Stop a random node";
  const node = nodeByKey(state.selected);
  store.setSource(node ? labelForKey(node.key) : null, unavailable || !node || node.joining);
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
    ? `Active ${changes.join(" · ")}. Reset to apply changes and remove all nodes.`
    : "";
}

// Name the key, since the outlines on the ring mark its copies.
function describeKey(record) {
  return `${shortName(record.name)} · ${describeCopies(record)}`;
}

function updateSelection() {
  const node = nodeByKey(state.selected);
  const record = store.active;
  ring.setFocus(state.selected, state.keyCentered ? record.id : null);
  ring.setData(record, liveKeysByNode(store.records));
  const count = state.snapshot.count;
  ring.setCenter(
    count === 0 ? "No nodes" : count === 1 ? "1 node" : `${count} nodes`,
    count === 0 ? "Add a node to start" : record ? describeKey(record) : "Kademlia ID space",
  );
  // The text in the ring is hidden from screen readers.
  elements.ringStatus.textContent = count === 0 ? "No nodes. Add a node to start" : "";
  updateFocus(node, record);
  updateFilter();
}

let filtered = "";

function shows(message) {
  return isShown(message, {
    node: state.selected,
    key: state.keyCentered ? store.active.id : null,
    kind: state.kind,
  });
}

// The ring and the table show the same messages.
function updateFilter() {
  const about = state.selected !== null ? labelForKey(state.selected)
    : state.keyCentered ? shortName(store.active.name) : null;
  elements.messageScope.textContent = [about, state.kind].filter(Boolean).join(" · ");

  const filter = JSON.stringify([state.selected, state.keyCentered && store.active.id, state.kind]);
  if (filter !== filtered) {
    filtered = filter;
    events.filter(shows);
    ring.filterMessages(shows);
  }
  // A filter can remove a highlighted row, and a bucket goes with its node.
  if (highlighted && !highlighted.isConnected) clearHighlight();
}

// A single node has no live node to talk to.
function nextStep(count) {
  if (count === 0) return "";
  return count === 1 ? "Add another node to see them talk" : "Select a node to store or read a value";
}

const BACK_HINT = window.matchMedia("(pointer: coarse)").matches
  ? "Tap outside to go back"
  : "Press Esc or click outside to go back";

// The lines below the ring describe what is in the center.
function updateFocus(node, record) {
  const bucket = highlighted?.dataset.index;
  const keys = node ? heldKeys(store.records, node.key) : [];
  const [title, caption] = node && bucket !== undefined
    ? [`Node ${labelForKey(node.key)}`, describeRing(Number(bucket)).join(" · ")]
    : node ? [`Node ${labelForKey(node.key)}`, describeNode(node, keys)]
    : state.keyCentered ? [shortName(record.name), describeCopies(record)]
    : ["", nextStep(state.snapshot.count)];
  elements.focusTitle.textContent = title;
  elements.focusCaption.textContent = caption;
  elements.focusHint.textContent = state.keyCentered ? BACK_HINT : "";
  updateKeys(keys);
  elements.focusKeys.hidden = keys.length === 0;
  // Out of sight, a badge keeps its focus.
  elements.focusKeys.classList.toggle("is-covered", caption !== "");
  elements.copyId.hidden = !node;
  if (node) elements.copyId.setAttribute("aria-label", `Copy ID of node ${labelForKey(node.key)}`);
  elements.showRing.hidden = !node && !state.keyCentered;
  const origin = state.keyCentered && nodeByKey(state.openedFrom);
  elements.showRing.setAttribute("aria-label", origin ? `Back to node ${labelForKey(origin.key)}` : "Back to the ring");
}

// The key badges say the rest.
function describeNode(node, keys) {
  if (state.copied) return "ID copied";
  if (node.joining) return "Joining…";
  return keys.length ? "" : "No keys";
}

let shownKeys = "";

function updateKeys(keys) {
  const next = JSON.stringify(keys);
  if (next === shownKeys) return;
  shownKeys = next;
  const list = elements.focusKeys;
  const focused = list.contains(document.activeElement) ? document.activeElement.dataset.id : null;
  list.replaceChildren(...keys.map(({ id, name, deleted }) => {
    const badge = element("button", `key-badge${deleted ? " is-deleted" : ""}`, shortName(name));
    badge.type = "button";
    badge.dataset.id = id;
    badge.title = deleted ? `${name} · deleted` : name;
    badge.setAttribute("aria-label", `Show key ${badge.title}`);
    badge.addEventListener("click", () => openKey(id));
    const item = element("li");
    item.append(badge);
    return item;
  }));
  if (focused) (keyBadge(focused) ?? list.querySelector("button") ?? elements.copyId).focus({ preventScroll: true });
}

function keyBadge(id) {
  return elements.focusKeys.querySelector(`[data-id="${id}"]`);
}

// Move a key to the center, with the nodes around it by distance.
function openKey(id) {
  const origin = state.selected;
  store.show(id);
  clearSelection({ keyCentered: true });
  state.openedFrom = origin;
  updateSelection();
  elements.showRing.focus({ preventScroll: true });
}

// The inner ring can hold more than one bucket.
function describeRing(index) {
  const buckets = state.buckets.filter((bucket) => ringOf(bucket.index) === index);
  if (buckets.length < 2) return [`Bucket ${buckets[0]?.index ?? index}`, buckets[0]?.summary ?? "empty"];
  const total = (list) => buckets.reduce((sum, bucket) => sum + bucket[list].length, 0);
  const waiting = total("replacements");
  return [`Buckets ${index} and up`, `${total("contacts")} contacts${waiting ? ` · ${waiting} waiting` : ""}`];
}

function clearSelection({ keyCentered = false } = {}) {
  state.selected = null;
  state.keyCentered = keyCentered;
  state.inspectionSequence += 1;
  clearCopied();
  showBuckets(null);
  updateSelection();
  updateControls();
}

function applySnapshot(snapshot) {
  state.snapshot = snapshot;
  if (state.selected !== null && !nodeByKey(state.selected)) clearSelection();
  if (snapshot.count === 0) state.keyCentered = false;
  ring.render(snapshot);
  updateSelection();
  updateControls();
}

let copyTimer;

function clearCopied() {
  window.clearTimeout(copyTimer);
  state.copied = false;
  elements.copyStatus.textContent = "";
}

async function copyNodeId() {
  const node = nodeByKey(state.selected);
  if (!node) return;
  clearCopied();
  try {
    await navigator.clipboard.writeText(node.id);
  } catch {
    toasts.error(`Couldn’t copy. The full ID is ${node.id}`);
    updateSelection();
    return;
  }
  if (node.key !== state.selected) return;
  state.copied = true;
  elements.copyStatus.textContent = "Node ID copied";
  updateSelection();
  copyTimer = window.setTimeout(() => {
    clearCopied();
    updateSelection();
  }, 2000);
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
  updateFocus(nodeByKey(state.selected), store.active);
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
    updateFocus(nodeByKey(state.selected), store.active);
  }
  // Rings and rows also move under a still pointer, which means nothing.
  target.addEventListener("pointermove", (event) => {
    if (event.pointerType === "mouse" && highlighted !== target) show();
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

function describeContact(contact) {
  const health = !contact.online ? " stopped" : contact.stale ? " stale" : "";
  return `${labelForKey(contact.key)}${health}`;
}

function describeBucket({ index, contacts, replacements }, k) {
  const waiting = replacements.length;
  const list = (members) => members.map(describeContact).join(", ");
  return {
    index,
    contacts,
    replacements,
    summary: waiting ? `${contacts.length} of ${k} · ${waiting} waiting` : `${contacts.length} of ${k} contacts`,
    description: `Bucket ${index}: ${list(contacts) || "empty"}${waiting ? `. Waiting: ${list(replacements)}` : ""}`,
  };
}

// Pass null without a routing table to show.
function showBuckets(buckets) {
  state.buckets = buckets ?? [];
  ring.setBuckets(buckets);
  if (highlighted && !highlighted.isConnected) clearHighlight();
  elements.routingSummary.replaceChildren(...state.buckets.map(({ description }) => element("li", "", description)));
  elements.routingSummary.hidden = buckets === null;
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
    const { buckets, k } = payload.inspection;
    showBuckets(buckets.map((bucket) => describeBucket(bucket, k)));
    updateSelection();
  } catch (error) {
    if (!quiet && sequence === state.inspectionSequence) toasts.error(error.message);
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

function handleNodeEvent({ change, node, bootstrap }) {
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
  // With others around, a node has only been added once it has joined them.
  if (change === "started" && node.joining) return;
  toasts.show(`Node ${labelForKey(node.key)} ${change}${bootstrap ? ` through ${labelForKey(bootstrap)}` : ""}`);
}

function handleProtocolEvent(event) {
  if (event?.type === "operation") {
    // A key opened in the meantime stays in the center.
    store.start(event, { show: !state.keyCentered });
    updateSelection();
    ring.showOperation(event.key);
  }
  if (event?.type === "entry") {
    store.entry(event);
    updateSelection();
  }
  if (event?.type === "message") {
    const message = withRequest(event);
    if (shows(message)) ring.showMessage(message);
    events.message(message);
  }
  if (event?.type === "timeout") events.timeout(event);
  if (event?.type === "lookup" || event?.type === "routing") scheduleInspection(event.key);
  if (event?.type === "node") handleNodeEvent(event);
}

async function selectNode(key) {
  if (key === state.selected) {
    clearSelection();
    return;
  }

  state.selected = key;
  state.keyCentered = false;
  clearHighlight();
  clearCopied();
  showBuckets(null);
  updateSelection();
  updateControls();
  await refreshInspection({ quiet: false });
}

// Disabling the triggering control can move focus to the document. Leave
// focus alone if the user has already moved on while the VM was busy, or has
// opened a popover, which it would close.
function restoreFocus(...controls) {
  if (settingsOpen() || store.isOpen) return;
  const active = document.activeElement;
  if (active === document.body || active.matches(":disabled") || active.closest("[hidden]")) {
    controls.find((control) => !control.closest("[hidden]"))?.focus();
  }
}

async function runAction(action, ...returnFocus) {
  if (state.busy || state.failed) return;
  setBusy(true);

  try {
    await action();
  } catch (error) {
    toasts.error(error.message);
  } finally {
    setBusy(false);
    restoreFocus(...returnFocus);
  }
}

// The network starts empty, with the settings on the page.
async function startNetwork() {
  const values = settings.map(([, , select]) => select.value === "off" ? "off" : Number(select.value));
  const { snapshot } = await callNetwork(["reset", ...values]);
  clearSelection();
  ring.clear();
  state.identities = [];
  state.labels.clear();
  withRequest = createRequestTracker();
  events.reset();
  toasts.clear();
  store.reset();
  applySnapshot(snapshot);
  updateSettings();
}

async function addNode() {
  // Only wait for the VM to accept the node. Its join finishes via events.
  const focused = document.activeElement;
  state.adding = true;
  updateControls();
  try {
    await callNetwork(["add_node"]);
  } catch (error) {
    toasts.error(error.message);
  } finally {
    state.adding = false;
    updateControls();
    restoreFocus(focused === elements.addNode && elements.addNode.disabled ? elements.stopNode : focused);
  }
}

function stopNode() {
  const nodes = state.snapshot.nodes;
  const ready = nodes.filter((node) => !node.joining);
  const key = state.selected ?? ready[Math.floor(Math.random() * ready.length)].key;
  const next = nodes.length > 1 ? elements.stopNode : elements.addNode;
  return runAction(() => callNetwork(["remove_node", key]), next);
}

function resetNetwork() {
  // Move the focus before its button disappears with the settings.
  setSettingsOpen(false);
  elements.toggleSettings.focus({ preventScroll: true });
  return runAction(startNetwork);
}

function runStore(action, name, args, button) {
  const source = state.selected;
  // The button is gone if the node leaves the center in the meantime.
  const node = byId("ring").querySelector(".node.is-selected");
  return runAction(async () => {
    const result = await callNetwork([action, source, name, ...args]).catch(({ message }) => ({ error: message }));
    toasts.show(describeResult(action, name, result), { failed: Boolean(result.error || result.conflict) });
  }, button, node);
}

async function boot() {
  setBusy(true);

  try {
    if (!(await enableIsolation())) return;

    state.popcorn = await Popcorn.init({ onEvent: handleProtocolEvent });
    elements.bootMessage.hidden = true;
    await startNetwork();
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

function isCentered() {
  return state.selected !== null || state.keyCentered;
}

// A key opened from a node goes back to that node.
function dismissSelection() {
  const active = document.activeElement;
  // Leave focus alone elsewhere.
  const losesFocus = byId("ring").contains(active) || elements.focusLine.contains(active);
  const origin = state.keyCentered && nodeByKey(state.openedFrom);
  let target;
  if (origin) {
    selectNode(origin.key);
    target = keyBadge(store.active.id) ?? elements.showRing;
  } else {
    target = byId("ring").querySelector(".node.is-selected")
      ?? [elements.stopNode, elements.addNode, elements.toggleSettings].find((button) => !button.disabled);
    clearSelection();
  }
  if (losesFocus) target?.focus({ preventScroll: true });
}

function settingsOpen() {
  return elements.toggleSettings.getAttribute("aria-expanded") === "true";
}

function setSettingsOpen(open) {
  elements.toggleSettings.setAttribute("aria-expanded", String(open));
}

const kinds = [...document.querySelectorAll(".legend button")];
for (const button of kinds) {
  button.addEventListener("click", () => {
    state.kind = state.kind === button.dataset.kind ? null : button.dataset.kind;
    for (const other of kinds) other.setAttribute("aria-pressed", String(other.dataset.kind === state.kind));
    updateFilter();
  });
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
elements.stopNode.addEventListener("click", stopNode);
elements.reset.addEventListener("click", resetNetwork);
const EMPTY_PAGE = "html, body, .site-shell, main, .workspace, .stage, .stage-canvas, .focus-line, .focus-row";
const DOUBLE_CLICK_MS = 400;
const DRAG_PX = 8;
let press = null;
let pressedNode = null;
let lastClick = -Infinity;
let isRepeated = false;
document.addEventListener("pointerdown", ({ target, clientX, clientY }) => {
  press = { target, clientX, clientY, closesPopover: store.isOpen || settingsOpen() };
}, { capture: true });
document.addEventListener("click", (event) => {
  isRepeated = event.timeStamp - lastClick < DOUBLE_CLICK_MS;
  lastClick = event.timeStamp;
  // A press that closes a popover leaves the node in the center. Keys have no detail.
  if (event.detail && press?.closesPopover && event.target.closest(".node.is-selected")) event.stopPropagation();
}, { capture: true });

// Closing a popover, dragging and double-clicking don't go back.
function goesBack({ clientX, clientY }) {
  return isCentered() && !isRepeated && !press?.closesPopover
    && Math.hypot(clientX - press?.clientX, clientY - press?.clientY) < DRAG_PX;
}

byId("ring").addEventListener("pointerdown", (event) => {
  pressedNode = event.target.closest(".node");
});
byId("ring").addEventListener("click", (event) => {
  if (event.target.closest(".node")) return;
  // A node can move away between the press and the release.
  if (pressedNode?.isConnected) selectNode(Number(pressedNode.dataset.key));
  else if (goesBack(event)) dismissSelection();
});
// The empty page around the ring goes back too, but not text or controls.
document.addEventListener("click", (event) => {
  if (event.target.matches(EMPTY_PAGE) && press?.target.matches(EMPTY_PAGE) && goesBack(event)) dismissSelection();
});
elements.focusKeys.addEventListener("wheel", (event) => {
  const list = elements.focusKeys;
  const atEnd = event.deltaY < 0 ? list.scrollLeft <= 0 : list.scrollLeft + list.clientWidth >= list.scrollWidth - 1;
  if (atEnd || event.deltaX !== 0 || event.ctrlKey) return;
  // A mouse can only scroll vertically.
  event.preventDefault();
  list.scrollLeft += event.deltaY;
}, { passive: false });
elements.copyId.addEventListener("click", copyNodeId);
elements.showRing.addEventListener("click", dismissSelection);
document.addEventListener("keydown", (event) => {
  if (event.key !== "Escape") return;
  if (settingsOpen()) {
    setSettingsOpen(false);
    elements.toggleSettings.focus({ preventScroll: true });
  } else if (isCentered()) {
    dismissSelection();
  }
});

updateControls();
boot();
