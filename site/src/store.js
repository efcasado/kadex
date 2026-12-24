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

// Short enough for the line below the ring, whatever a node holds.
export function describeHoldings(records, node) {
  const kinds = [...records].filter(({ holders }) => holders.has(node));
  const names = kinds.filter(({ holders }) => holders.get(node) === "value").map(({ name }) => shortName(name));
  const deleted = kinds.length - names.length;
  if (!kinds.length) return "No keys";
  const shown = names.slice(0, deleted ? 1 : 2);
  const more = names.length - shown.length;
  if (more) shown[shown.length - 1] += ` +${more}`;
  return [...shown, deleted && (deleted === 1 ? "1 tombstone" : `${deleted} tombstones`)].filter(Boolean).join(" · ");
}

export function describeResult(action, name, result) {
  const nodes = result.count === 1 ? "1 node" : `${result.count} nodes`;
  if (result.error) return `“${name}” failed. ${result.error}`;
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

export function createStore({ run }) {
  const form = document.getElementById("store-form");
  const key = document.getElementById("store-key");
  const value = document.getElementById("store-value");
  const ttl = document.getElementById("store-ttl");
  const ttlField = document.getElementById("ttl-field");
  const submit = document.getElementById("run");
  const choose = document.getElementById("choose-action");
  const menu = document.getElementById("operations");
  const records = new Map();
  // Each action keeps its own TTL, so a short put never shortens a delete.
  const ttls = { put: DEFAULT_TTL, delete: DEFAULT_TTL };
  let action = "put";
  let active = null;

  function setMenu(open) {
    menu.hidden = !open;
    choose.setAttribute("aria-expanded", String(open));
    if (open) menu.querySelector('[aria-pressed="true"]').focus();
  }

  function select(next) {
    action = next;
    submit.textContent = action[0].toUpperCase() + action.slice(1);
    document.getElementById("value-field").hidden = action !== "put";
    value.required = action === "put";
    ttlField.hidden = action === "get";
    if (action !== "get") {
      ttl.value = ttls[action];
      ttlField.title = TTL_HELP[action];
      ttl.setAttribute("aria-label", `TTL. ${TTL_HELP[action]}`);
    }
    for (const option of menu.children) option.setAttribute("aria-pressed", String(option.dataset.action === next));
    setMenu(false);
  }

  choose.addEventListener("click", () => setMenu(menu.hidden));
  menu.addEventListener("click", (event) => {
    const option = event.target.closest("button");
    if (option) {
      select(option.dataset.action);
      submit.focus();
    }
  });
  document.addEventListener("keydown", (event) => {
    if (menu.hidden) return;
    if (event.key === "Escape") {
      event.stopImmediatePropagation();
      setMenu(false);
      choose.focus();
    } else if (event.key === "ArrowUp" || event.key === "ArrowDown") {
      event.preventDefault();
      const options = [...menu.children];
      const index = options.indexOf(document.activeElement);
      options[(index + (event.key === "ArrowUp" ? -1 : 1) + options.length) % options.length].focus();
    }
  });
  for (const event of ["pointerdown", "focusin"]) {
    document.addEventListener(event, ({ target }) => {
      if (!menu.hidden && !choose.contains(target) && !menu.contains(target)) setMenu(false);
    });
  }

  ttl.addEventListener("change", () => {
    ttls[action] = ttl.value;
  });
  key.addEventListener("input", () => {
    key.setCustomValidity(key.value.trim() ? "" : "Enter a key.");
  });
  form.addEventListener("submit", (event) => {
    event.preventDefault();
    if (submit.disabled || !key.value.trim()) return;
    key.value = key.value.trim();
    const args = { put: [value.value, Number(ttl.value)], get: [], delete: [Number(ttl.value)] };
    run(action, key.value, args[action]);
  });

  function start(event) {
    if (active && !active.holders.size) records.delete(active.id);
    active = records.get(event.id) ?? { name: event.name, id: event.id, holders: new Map() };
    records.set(event.id, active);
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
    select("put");
  }

  function disable(disabled) {
    submit.disabled = choose.disabled = key.disabled = value.disabled = ttl.disabled = disabled;
    if (disabled) setMenu(false);
  }

  select(action);

  return {
    start, entry, remove, reset, disable,
    get active() { return active; },
    nameOf: (id) => records.get(id)?.name,
    get records() { return records.values(); },
  };
}
