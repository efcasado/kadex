import { element } from "./dom.js";
import { isReply, messageFamily, shortId } from "./ring.js";
import { describeResult } from "./store.js";

const LOG_SIZE = 6;
const RESULT_HOLD_MS = 5000;

function timestamp(elapsed) {
  const minutes = Math.floor(elapsed / 60000);
  const seconds = (elapsed % 60000) / 1000;
  return `${String(minutes).padStart(2, "0")}:${seconds.toFixed(3).padStart(6, "0")}`;
}

function messageDetail(event) {
  if (event.target_id) return `target ${shortId(event.target_id, 6)}`;
  if (event.kind === "NODES") return `${event.contact_count} contact${event.contact_count === 1 ? "" : "s"}`;
  return "";
}

export function operationDetail(action, name, result) {
  if (result.error) return `${name} · ${result.error}`;
  if (result.conflict) return `${name} · ${describeResult(action, name, result)}`;
  if (action === "get") return result.missing ? `${name} · not found` : `${name} = ${result.value}`;
  const [singular, plural] = action === "put" ? ["copy", "copies"] : ["node", "nodes"];
  return `${name} · ${result.count} ${result.count === 1 ? singular : plural}`;
}

export function createEventLog({ list, announcement, labelForKey, linkToRing, clearHighlight }) {
  let startedAt = performance.now();
  // The toolbar serializes store commands, even while joins and maintenance run.
  let pending = null;
  let latestResult = null;
  let keepUntil = 0;

  function reset() {
    pending = null;
    latestResult = null;
    list.replaceChildren();
    announcement.textContent = "";
    startedAt = performance.now();
  }

  function publish(row, title) {
    const now = performance.now();
    row.querySelector("time").textContent = timestamp(Math.floor(now - startedAt));
    row.title = title;
    row.querySelector("button")?.setAttribute("aria-label", `Highlight ${title}`);
    const focused = row.contains(document.activeElement);
    list.prepend(row);
    if (focused) row.querySelector("button").focus({ preventScroll: true });

    if (list.childElementCount > LOG_SIZE) {
      let oldest = list.lastElementChild;
      while (oldest === pending?.row || (oldest === latestResult && now < keepUntil)) {
        oldest = oldest.previousElementSibling;
      }
      if (oldest.classList.contains("is-highlighted")) clearHighlight();
      oldest.remove();
    }
  }

  function render({ kind, family = "other", keys = [], detail = "", duration, title, request, reply, status }) {
    const row = element("li", `log-row kind-${family}`);
    if (status) row.classList.add(status);
    if (request) row.dataset.request = request;
    if (reply) row.classList.add("is-reply");
    row.append(element("time", "log-time"), element("span", "log-kind", kind));
    if (keys.length) {
      const route = element("button", "log-route", keys.map(labelForKey).join(" → "));
      route.type = "button";
      row.append(route);
      linkToRing(row, { keys });
    }
    row.append(element("span", "log-detail", detail));
    if (duration != null) row.append(element("span", "log-duration", `${duration} ms`));
    publish(row, title);
    return row;
  }

  function announce(row) {
    latestResult = row;
    keepUntil = performance.now() + RESULT_HOLD_MS;
    announcement.textContent = row.title;
  }

  function start({ action, name, key }) {
    const title = `${action.toUpperCase()} via Node ${labelForKey(key)} · ${name} in progress`;
    const row = render({
      kind: action, family: "data", keys: [key], detail: `${name} · pending`, title, status: "is-pending",
    });
    pending = { row, key };
    announcement.textContent = title;
  }

  function finish(action, name, result) {
    const detail = operationDetail(action, name, result);
    const status = result.error || result.conflict ? "is-error" : "is-result";
    const source = labelForKey(pending?.key ?? result.source);
    const via = source ? ` via Node ${source}` : "";
    const title = `${action.toUpperCase()}${via} · ${result.error ? detail : describeResult(action, name, result)}`;
    if (pending) {
      const { row } = pending;
      row.classList.replace("is-pending", status);
      row.querySelector(".log-detail").textContent = detail;
      publish(row, title);
      announce(row);
      pending = null;
    } else {
      // Validation can fail before the VM has picked a starting node.
      const keys = result.source == null ? [] : [result.source];
      announce(render({ kind: action, family: "data", keys, detail, title, status }));
    }
  }

  function error(detail, key) {
    const keys = key == null ? [] : [key];
    announce(render({ kind: "error", keys, detail, title: detail, status: "is-error" }));
  }

  function message(event) {
    const { kind, from, to, latency, request_id } = event;
    const detail = messageDetail(event);
    const route = `from Node ${labelForKey(from)} to Node ${labelForKey(to)}`;
    render({
      kind: kind.toLowerCase(), family: messageFamily(kind), keys: [from, to], detail,
      duration: latency, request: request_id, reply: isReply(kind),
      title: `${kind} ${route}, ${latency} ms in flight${detail ? " · " + detail : ""}`,
    });
  }

  function timeout({ request_id, key, duration }) {
    const row = list.querySelector(`[data-request="${request_id}"]:not(.is-reply)`);
    const reason = `timed out after ${duration} ms`;
    if (!row) {
      render({ kind: "timeout", keys: [key], duration, title: `Node ${labelForKey(key)} ${reason}`, status: "is-lost" });
      return;
    }
    row.classList.add("is-lost");
    row.querySelector(".log-duration").textContent = "timeout";
    publish(row, `${row.title} · ${reason}`);
  }

  function lookup({ reason, key, queries, duration }) {
    const refresh = reason === "refresh";
    const detail = `${queries} ${queries === 1 ? "query" : "queries"}`;
    render({
      kind: refresh ? "refresh" : "join_lookup", family: "lookup", keys: [key], detail, duration,
      title: `${refresh ? "Bucket refresh" : "Join lookup"} · Node ${labelForKey(key)} · ${detail} · ${duration} ms`,
    });
  }

  function repair({ action, name, key, count, duration }) {
    const detail = operationDetail(action, name, { count });
    render({
      kind: "repair", family: "data", keys: [key], detail, duration,
      title: `Repair by Node ${labelForKey(key)} · ${detail} · ${duration} ms`,
    });
  }

  function node({ change, node, bootstrap, error: failure }) {
    const detail = bootstrap ? `via ${labelForKey(bootstrap)}` : "";
    const title = `Node ${labelForKey(node.key)} ${change}${detail ? " " + detail : ""}`;
    const row = render({
      kind: change, keys: [node.key], detail: failure || detail, title: failure || title,
      status: failure ? "is-error" : null,
    });
    if (failure || change === "stopped") announce(row);
  }

  function pair(requestId, on) {
    for (const row of list.querySelectorAll(`[data-request="${requestId}"]`)) {
      row.classList.toggle("is-paired", on);
    }
  }

  return { start, finish, error, message, timeout, lookup, repair, node, pair, reset };
}
