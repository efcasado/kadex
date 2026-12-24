export function liveKeysByNode(records) {
  const keys = new Map();
  for (const { name, holders } of records) {
    for (const [node, kind] of holders) {
      if (kind !== "value") continue;
      if (!keys.has(node)) keys.set(node, []);
      keys.get(node).push(name);
    }
  }
  return keys;
}

export function describeCopies(record) {
  const count = [...record.holders.values()].filter((kind) => kind === "value").length;
  const deleted = record.holders.size - count;
  if (!count && !deleted) return "No copies";
  return [
    count && (count === 1 ? "1 copy" : `${count} copies`),
    deleted && (deleted === 1 ? "1 tombstone" : `${deleted} tombstones`),
  ].filter(Boolean).join(" · ");
}

export function shortName(name) {
  const letters = Array.from(name);
  return letters.length > 10 ? letters.slice(0, 9).join("") + "…" : name;
}

// The keys a node holds, starting with the newest.
export function heldKeys(records, node) {
  return [...records]
    .filter(({ holders }) => holders.has(node))
    .map(({ id, name, holders }) => ({ id, name, deleted: holders.get(node) === "tombstone" }))
    .reverse();
}

export function describeResult(action, name, result) {
  const nodes = result.count === 1 ? "1 node" : `${result.count} nodes`;
  if (result.error) return `Couldn’t ${action} “${name}”. ${result.error}`;
  if (result.conflict) {
    const reason = result.conflict === "exists"
      ? `“${name}” already has another value. Try a new key.`
      : `A deletion marker blocks “${name}”. Try a new key.`;
    return result.count ? `${nodes} accepted the write. ${reason}` : reason;
  }
  if (action === "get") return result.missing ? `“${name}” was not found.` : `${name} = ${result.value}`;
  if (action === "delete") return `“${name}” marked as deleted on ${nodes}.`;
  return `“${name}” stored on ${nodes}.`;
}

const DEFAULT_TTL = "86400";
const TTL_HELP = {
  put: "How long the value lives, starting before lookup",
  delete: "How long the key stays blocked. An older copy can return after a short one.",
};

// Each operation opens the same form under its button, with the fields it needs.
export function createStore({ run }) {
  const form = document.getElementById("store-form");
  const actions = document.getElementById("node-actions");
  const buttons = [...actions.querySelectorAll("[data-action]")];
  const key = document.getElementById("store-key");
  const value = document.getElementById("store-value");
  const ttl = document.getElementById("store-ttl");
  const valueField = document.getElementById("value-field");
  const ttlField = document.getElementById("ttl-field");
  const submit = document.getElementById("run");
  const records = new Map();
  // Each action keeps its own TTL, so a short put never shortens a delete.
  const ttls = { put: DEFAULT_TTL, delete: DEFAULT_TTL };
  let active = null;
  let source = null;
  // The button whose form is open.
  let opened = null;

  function open(button) {
    const { action } = button.dataset;
    opened = button;
    for (const other of buttons) other.setAttribute("aria-expanded", String(other === button));
    submit.textContent = `${button.textContent} through ${source}`;
    form.setAttribute("aria-label", `${button.textContent} through node ${source}`);
    // A hidden field must not block the form.
    valueField.hidden = value.disabled = action !== "put";
    ttlField.hidden = action === "get";
    if (action !== "get") {
      ttl.value = ttls[action];
      ttlField.title = TTL_HELP[action];
      ttl.setAttribute("aria-label", `TTL. ${TTL_HELP[action]}`);
    }
    form.hidden = false;
    form.scrollIntoView({ block: "nearest" });
    // Focusing a field on a phone opens the keyboard over the ring.
    if (window.matchMedia("(pointer: fine)").matches) key.select();
    else submit.focus({ preventScroll: true });
  }

  function close() {
    opened?.setAttribute("aria-expanded", "false");
    opened = null;
    form.hidden = true;
  }

  for (const button of buttons) {
    button.addEventListener("click", () => (opened === button ? close() : open(button)));
  }
  document.addEventListener("keydown", (event) => {
    if (!opened || event.key !== "Escape") return;
    event.stopImmediatePropagation();
    const button = opened;
    close();
    button.focus({ preventScroll: true });
  });
  for (const event of ["pointerdown", "focusin"]) {
    document.addEventListener(event, ({ target }) => {
      if (opened && !actions.contains(target)) close();
    });
  }

  ttl.addEventListener("change", () => {
    // The browser's own list of options can outlast the form.
    if (opened) ttls[opened.dataset.action] = ttl.value;
  });
  key.addEventListener("input", () => {
    key.setCustomValidity(key.value.trim() ? "" : "Enter a key.");
  });
  form.addEventListener("submit", (event) => {
    event.preventDefault();
    if (!opened || !key.value.trim()) return;
    key.value = key.value.trim();
    const button = opened;
    const { action } = button.dataset;
    const args = { put: [value.value, Number(ttl.value)], get: [], delete: [Number(ttl.value)] };
    close();
    run(action, key.value, args[action], button);
  });

  // The node that starts the operations, or null without one.
  function setSource(label, disabled) {
    if (label !== source || disabled) close();
    source = label;
    actions.hidden = label === null;
    for (const button of buttons) button.disabled = disabled;
  }

  function show(id) {
    active = records.get(id);
  }

  function start(event, { show }) {
    if (show && active && !active.holders.size) records.delete(active.id);
    const record = records.get(event.id) ?? { name: event.name, id: event.id, holders: new Map() };
    records.set(event.id, record);
    if (show) active = record;
  }

  function entry({ id, kind, key: node }) {
    const record = records.get(id);
    if (!record) return;
    if (kind === "removed") {
      record.holders.delete(node);
      if (!record.holders.size && active !== record) records.delete(id);
    } else {
      record.holders.set(node, kind);
    }
  }

  function remove(node) {
    for (const record of records.values()) {
      record.holders.delete(node);
      if (!record.holders.size && active !== record) records.delete(record.id);
    }
  }

  function reset() {
    active = null;
    records.clear();
    form.reset();
    key.setCustomValidity("");
    ttls.put = ttls.delete = DEFAULT_TTL;
  }

  return {
    start, entry, remove, reset, setSource, show,
    get isOpen() { return opened !== null; },
    get active() { return active; },
    nameOf: (id) => records.get(id)?.name,
    get records() { return records.values(); },
  };
}
