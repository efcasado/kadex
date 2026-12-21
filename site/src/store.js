import { labelForKey, shortId } from "./ring.js";

export function describeCopies(record) {
  const count = [...record.holders.values()].filter((kind) => kind === "value").length;
  const deleted = record.holders.size - count;
  if (!count && !deleted) return "No copies";
  return [
    count && (count === 1 ? "1 copy" : `${count} copies`),
    deleted && (deleted === 1 ? "1 tombstone" : `${deleted} tombstones`),
  ].filter(Boolean).join(" · ");
}

export function describeResult(action, name, result) {
  const nodes = result.count === 1 ? "1 node" : `${result.count} nodes`;
  if (result.conflict) {
    const reason = result.conflict === "exists"
      ? "Another value already exists. Try a new key."
      : "A deletion marker blocks this key. Try a new key.";
    return result.count ? `${nodes} accepted the write. ${reason}` : reason;
  }
  if (action === "get") return result.missing ? `“${name}” was not found.` : `${name} = ${result.value}`;
  if (action === "delete") return `“${name}” marked as deleted on ${nodes}.`;
  return `“${name}” stored on ${nodes}.`;
}

export function createStore({ run, focus }) {
  const form = document.getElementById("store-form");
  const key = document.getElementById("store-key");
  const value = document.getElementById("store-value");
  const submit = document.getElementById("run");
  const choose = document.getElementById("choose-action");
  const menu = document.getElementById("operations");
  const list = document.getElementById("keys");
  const records = new Map();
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

  key.addEventListener("input", () => {
    key.setCustomValidity(key.value.trim() ? "" : "Enter a key.");
  });
  form.addEventListener("submit", (event) => {
    event.preventDefault();
    if (submit.disabled || !key.value.trim()) return;
    key.value = key.value.trim();
    run(action, key.value, value.value);
  });

  function render() {
    const rows = [];
    for (const record of records.values()) {
      if (!record.holders.size) continue;
      const row = document.createElement("button");
      row.className = "key-row";
      row.title = record.id;
      row.setAttribute("aria-pressed", String(active === record));
      const name = document.createElement("strong");
      name.textContent = record.name;
      const id = document.createElement("code");
      id.textContent = shortId(record.id);
      const holders = document.createElement("span");
      holders.className = "holders";
      const labels = [];
      for (const [node, kind] of [...record.holders].sort(([a], [b]) => a - b)) {
        const badge = document.createElement("span");
        badge.className = kind;
        badge.textContent = labelForKey(node);
        badge.title = `Node ${badge.textContent} · ${kind === "value" ? "stored" : "deleted"}`;
        labels.push(badge.title);
        holders.append(badge);
      }
      row.append(name, id, holders);
      row.setAttribute("aria-label", `${record.name}, ${labels.join(", ")}`);
      row.addEventListener("click", () => selectKey(record));
      rows.push(row);
    }
    list.replaceChildren(...rows);
    document.getElementById("keys-empty").hidden = rows.length > 0;
    document.getElementById("key-count").textContent = rows.length ? "copies by node" : "0 keys";
  }

  function selectKey(record) {
    if (submit.disabled) return;
    active = record;
    key.value = record.name;
    key.setCustomValidity("");
    select("get");
    focus(record);
    render();
    submit.focus({ preventScroll: true });
  }

  function start(event) {
    if (active && !active.holders.size) records.delete(active.id);
    active = records.get(event.id) ?? { name: event.name, id: event.id, holders: new Map() };
    records.set(event.id, active);
    render();
  }

  function entry({ id, kind, key: node }) {
    const record = records.get(id);
    if (!record) return;
    if (kind === "removed") record.holders.delete(node);
    else record.holders.set(node, kind);
    render();
  }

  function remove(node) {
    for (const record of records.values()) {
      record.holders.delete(node);
      if (!record.holders.size && active !== record) records.delete(record.id);
    }
    render();
  }

  function reset() {
    active = null;
    records.clear();
    form.reset();
    key.setCustomValidity("");
    select("put");
    render();
  }

  function disable(disabled) {
    submit.disabled = choose.disabled = key.disabled = value.disabled = disabled;
    if (disabled) setMenu(false);
  }

  return {
    start, entry, remove, reset, disable, selectKey,
    get active() { return active; },
    get records() { return records.values(); },
  };
}
