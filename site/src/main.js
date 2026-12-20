import { Popcorn } from "@swmansion/popcorn";
import { createRing, randomId, shortId } from "./ring.js";

const byId = (id) => document.getElementById(id);
const elements = {
  addNode: byId("add-node"),
  removeNode: byId("remove-node"),
  reset: byId("reset"),
  nodeCount: byId("node-count"),
  vmStatus: byId("vm-status"),
  vmStatusText: byId("vm-status-text"),
  bootMessage: byId("boot-message"),
  selectionHint: byId("selection-hint"),
  activityKind: byId("activity-kind"),
  activityText: byId("activity-text"),
  actionStatus: byId("action-status"),
  inspectorEmpty: byId("inspector-empty"),
  inspectorContent: byId("inspector-content"),
  inspectorNodeLabel: byId("inspector-node-label"),
  inspectorNodeId: byId("inspector-node-id"),
  inspectorSummary: byId("inspector-summary"),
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
  target: null,
  targetId: null,
  results: [],
  busy: true,
  ready: false,
  failed: false,
  inspectionSequence: 0,
  inspectionTimer: null,
  bucketSignatures: new Map(),
};

const ring = createRing(byId("ring"), { onSelect: selectNode });

function element(tag, className, text) {
  const node = document.createElement(tag);
  if (className) node.className = className;
  if (text !== undefined) node.textContent = text;
  return node;
}

function nodeByKey(key) {
  return state.snapshot.nodes.find((node) => node.key === key);
}

function nodeLabel(key) {
  return nodeByKey(key)?.label ?? "offline";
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
    setVmStatus(busy ? "busy" : "ready", busy ? "Exchanging messages" : "BEAM live");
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
}

function updateHint() {
  if (state.selected === null) {
    elements.selectionHint.textContent = "Click a node to inspect its live routing table.";
  } else if (state.results.length > 0) {
    elements.selectionHint.textContent = "Closest contacts are outlined. Change the network and watch the tables respond.";
  } else {
    elements.selectionHint.textContent = `Watch Node ${nodeLabel(state.selected)}’s table update, or look up a target from it.`;
  }
}

function updateSelection() {
  ring.updateSelection({ selected: state.selected, target: state.target, targetId: state.targetId });
  updateHint();
}

function updateInspectorVisibility() {
  const hasSelection = state.selected !== null;
  elements.inspectorEmpty.hidden = hasSelection;
  elements.inspectorContent.hidden = !hasSelection;
}

function clearLookup() {
  state.target = null;
  state.targetId = null;
  state.results = [];
  ring.clearResults();
  elements.lookupResult.hidden = true;
  elements.lookupResult.replaceChildren();
}

function closeInspector() {
  state.selected = null;
  state.inspectionSequence += 1;
  state.bucketSignatures = new Map();
  window.clearTimeout(state.inspectionTimer);
  clearLookup();
  updateInspectorVisibility();
  updateSelection();
  renderTargetOptions();
  updateControls();
}

function applySnapshot(snapshot) {
  state.snapshot = snapshot;
  elements.nodeCount.textContent = String(snapshot.count);

  if (state.selected !== null && !nodeByKey(state.selected)) {
    closeInspector();
  }

  ring.render(snapshot);
  renderTargetOptions();
  updateInspectorVisibility();
  updateSelection();
  updateControls();
}

function renderTargetOptions() {
  const previous = elements.lookupTarget.value;
  const options = state.snapshot.nodes
    .filter((node) => node.key !== state.selected)
    .map((node) => ({ value: String(node.key), label: `Node ${node.label} · ${node.short_id}` }));
  options.push({ value: "random", label: "Random identifier" });
  elements.lookupTarget.replaceChildren();

  for (const option of options) {
    const elementNode = element("option", "", option.label);
    elementNode.value = option.value;
    elements.lookupTarget.append(elementNode);
  }

  if (options.some((option) => option.value === previous)) {
    elements.lookupTarget.value = previous;
  }
}

function renderInspectorPlaceholder() {
  const node = nodeByKey(state.selected);
  if (!node) return;
  elements.inspectorNodeLabel.textContent = node.label;
  elements.inspectorNodeId.textContent = node.id;
  elements.inspectorNodeId.title = node.id;
  elements.inspectorSummary.textContent = "Reading live state…";
  elements.routingTable.replaceChildren(element("p", "routing-empty", "Reading routing table…"));
}

function contactChip(contact, replacement = false) {
  const chip = element("span", "contact-chip");
  chip.classList.toggle("is-offline", !contact.online);
  chip.classList.toggle("is-replacement", replacement);
  chip.title = `${contact.label} · ${contact.id}${contact.online ? "" : " · offline"}`;
  chip.append(element("strong", "", contact.label), element("code", "", contact.short_id));
  return chip;
}

function renderInspection(inspection) {
  elements.inspectorNodeLabel.textContent = inspection.node.label;
  elements.inspectorNodeId.textContent = inspection.node.id;
  elements.inspectorNodeId.title = inspection.node.id;
  const waiting = inspection.replacement_count > 0 ? ` · ${inspection.replacement_count} waiting` : "";
  elements.inspectorSummary.textContent = `${inspection.contact_count} contacts · ${inspection.buckets.length} buckets · k=${inspection.k}${waiting}`;
  elements.routingTable.replaceChildren();
  const nextSignatures = new Map();

  if (inspection.buckets.length === 0) {
    elements.routingTable.append(element("p", "routing-empty", "No contacts yet. Add a node or run a lookup."));
  }

  for (const bucket of inspection.buckets) {
    const signature = JSON.stringify(bucket);
    const row = element("div", "bucket-row");
    row.dataset.index = String(bucket.index);
    if (state.bucketSignatures.has(bucket.index) && state.bucketSignatures.get(bucket.index) !== signature) {
      row.classList.add("is-updated");
    }
    nextSignatures.set(bucket.index, signature);
    row.append(element("span", "bucket-index", `#${bucket.index}`));
    const groups = element("div", "bucket-groups");
    const contacts = element("div", "bucket-contacts");

    for (const contact of bucket.contacts) {
      contacts.append(contactChip(contact));
    }

    groups.append(contacts);

    if (bucket.replacements.length > 0) {
      const replacements = element("div", "bucket-replacements");
      replacements.title = "Replacement cache";
      for (const contact of bucket.replacements) {
        replacements.append(contactChip(contact, true));
      }
      groups.append(replacements);
    }

    row.append(groups);
    elements.routingTable.append(row);
  }

  state.bucketSignatures = nextSignatures;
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
    if (!quiet && sequence === state.inspectionSequence) {
      setStatus(error.message, true);
    }
  }
}

function scheduleInspection(event) {
  if (state.busy || state.selected === null) return;
  if (event.from !== state.selected && event.to !== state.selected) return;
  window.clearTimeout(state.inspectionTimer);
  state.inspectionTimer = window.setTimeout(() => refreshInspection(), 140);
}

function handleProtocolEvent(event) {
  if (event?.type !== "message") return;
  ring.showMessage(event);
  elements.activityKind.textContent = event.kind;
  elements.activityKind.dataset.kind = event.kind;
  elements.activityText.textContent = `${nodeLabel(event.from)} → ${nodeLabel(event.to)}`;
  scheduleInspection(event);
}

async function selectNode(key) {
  if (state.busy || key === state.selected) {
    if (key === state.selected && !state.busy) await refreshInspection({ quiet: false });
    return;
  }

  state.selected = key;
  state.bucketSignatures = new Map();
  clearLookup();
  renderTargetOptions();
  updateInspectorVisibility();
  updateSelection();
  updateControls();
  renderInspectorPlaceholder();
  setStatus("");
  await refreshInspection({ quiet: false });
}

async function runAction(request, pendingMessage, onSuccess) {
  if (state.busy || state.failed) return;
  setBusy(true);
  setStatus(pendingMessage);

  try {
    const payload = await callNetwork(request);
    await onSuccess(payload);
  } catch (error) {
    setStatus(error.message, true);
  } finally {
    setBusy(false);
  }
}

async function addNode() {
  await runAction(["add_node"], "Joining a new node…", async (payload) => {
    const inspectNewNode = state.selected === null;
    if (inspectNewNode) {
      state.selected = payload.node.key;
      state.bucketSignatures = new Map();
    }
    clearLookup();
    applySnapshot(payload.snapshot);
    if (inspectNewNode) renderInspectorPlaceholder();
    await refreshInspection({ quiet: false });
    const bootstrap = payload.bootstrap ? ` through Node ${nodeLabel(payload.bootstrap)}` : "";
    setStatus(`Node ${payload.node.label} joined${bootstrap}. Routing tables are updating live.`);
  });
}

async function removeNode() {
  const key = state.selected;
  if (key === null) return;
  const label = nodeLabel(key);

  await runAction(["remove_node", key], `Stopping Node ${label}…`, async (payload) => {
    closeInspector();
    applySnapshot(payload.snapshot);
    setStatus(`Node ${label} stopped. Peers can retain its contact until a lookup fails.`);
  });
}

async function resetNetwork() {
  if (state.busy || state.failed) return;
  closeInspector();
  ring.clearMessages();
  elements.activityKind.textContent = "";
  elements.activityText.textContent = "Waiting for messages";

  await runAction(["reset", 5], "Creating five fresh nodes…", async (payload) => {
    applySnapshot(payload.snapshot);
    setStatus("Five real nodes joined through Kadex. Select one to inspect it.");
  });
}

function renderLookupResult(payload) {
  elements.lookupResult.replaceChildren();
  elements.lookupResult.hidden = false;
  const count = payload.contacts.length;
  elements.lookupResult.append(element("strong", "", `${count} closest contact${count === 1 ? "" : "s"}`));

  if (count === 0) {
    elements.lookupResult.append(element("div", "", "No peers answered. Try another source or add a node."));
    return;
  }

  const contacts = element("div", "result-contacts");
  for (const contact of payload.contacts) {
    const chip = element("span", "", `${contact.label} · ${contact.short_id}`);
    chip.title = `${contact.id} · ${contact.prefix} shared prefix bits${contact.online ? "" : " · offline"}`;
    contacts.append(chip);
  }
  elements.lookupResult.append(contacts);
}

async function lookup(event) {
  event.preventDefault();
  const source = state.selected;
  if (source === null) return;
  const choice = elements.lookupTarget.value;
  const targetNode = choice === "random" ? null : nodeByKey(Number(choice));
  const target = targetNode ? targetNode.key : randomId();

  await runAction(["lookup", source, target], "Running an iterative FIND_NODE lookup…", async (payload) => {
    state.target = targetNode?.key ?? null;
    state.targetId = payload.target_id;
    state.results = payload.contacts;
    ring.setResults(payload.contacts);
    applySnapshot(payload.snapshot);
    renderLookupResult(payload);
    updateSelection();
    await refreshInspection();
    setStatus(`Lookup complete from Node ${nodeLabel(source)} · target ${shortId(payload.target_id)}.`);
  });
}

function clearLookupHighlight() {
  clearLookup();
  updateSelection();
}

async function boot() {
  setBusy(true);

  try {
    if (!window.crossOriginIsolated) {
      throw new Error("Cross-origin isolation is required. Serve the site with the included Popcorn headers.");
    }

    state.popcorn = await Popcorn.init({ onEvent: handleProtocolEvent });
    const payload = await callNetwork(["reset", 5]);
    applySnapshot(payload.snapshot);
    state.ready = true;
    elements.bootMessage.hidden = true;
    setStatus("Five real nodes joined through Kadex. Select one to inspect it.");
  } catch (error) {
    state.failed = true;
    setVmStatus("error", "VM unavailable");
    setStatus(error.message, true);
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
elements.lookupForm.addEventListener("submit", lookup);
elements.lookupTarget.addEventListener("change", clearLookupHighlight);

window.setInterval(() => {
  if (!state.busy && state.selected !== null && document.visibilityState === "visible") {
    refreshInspection();
  }
}, 2_000);

document.addEventListener("visibilitychange", () => {
  if (document.visibilityState === "visible" && !state.busy && state.selected !== null) {
    refreshInspection();
  }
});

boot();
