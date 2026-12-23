import { element } from "./dom.js";
import { messageClass } from "./messages.js";
import { shortId } from "./ring.js";
import { describeResult } from "./store.js";

const LOG_SIZE = 200;

function timestamp(elapsed) {
  const minutes = Math.floor(elapsed / 60000);
  const seconds = (elapsed % 60000) / 1000;
  return `${String(minutes).padStart(2, "0")}:${seconds.toFixed(3).padStart(6, "0")}`;
}

export function messageDetail({ kind, target_id, contact_count }) {
  if (target_id) return `target ${shortId(target_id, 6)}`;
  if (kind === "NODES") return `${contact_count} contact${contact_count === 1 ? "" : "s"}`;
  return "";
}

// Why a request was sent, with the key when it serves a store operation.
export function messageContext(request, nameOf) {
  if (!request?.context) return "";
  const name = ["put", "get", "delete", "repair"].includes(request.context) && nameOf(request.target_id);
  return name ? `${request.context} ${name}` : request.context;
}

export function createEventLog({ list, scroller, filter, announcement, labelForKey, nameOf, linkToRing, clearHighlight }) {
  let startedAt = performance.now();

  function reset() {
    list.replaceChildren();
    scroller.scrollTop = 0;
    announcement.textContent = "";
    startedAt = performance.now();
  }

  // Notes stay visible, since they explain the messages around them.
  function applyFilter(row) {
    row.hidden = filter.value !== "" && row.classList.contains("log-row") && row.dataset.context !== filter.value;
  }

  filter.addEventListener("change", () => {
    clearHighlight();
    for (const row of list.children) applyFilter(row);
    scroller.scrollTop = 0;
  });

  function publish(row) {
    applyFilter(row);
    list.prepend(row);
    // Hold older rows still while someone reads them.
    if (scroller.scrollTop > 0) scroller.scrollTop += row.offsetHeight;
    if (list.childElementCount > LOG_SIZE) {
      const oldest = list.lastElementChild;
      if (oldest.classList.contains("is-highlighted")) clearHighlight();
      oldest.remove();
    }
  }

  function cell(name, content) {
    const td = element("td", name);
    td.append(content);
    return td;
  }

  function highlightButton(text, title) {
    const button = element("button", "log-highlight", text);
    button.type = "button";
    button.setAttribute("aria-label", `Highlight ${title}`);
    return button;
  }

  function time() {
    return cell("log-time", timestamp(Math.floor(performance.now() - startedAt)));
  }

  function message(event) {
    const { kind, from, to, latency, request_id, request } = event;
    const detail = messageDetail(event);
    const context = messageContext(request, nameOf);
    const title = [
      `${kind} from Node ${labelForKey(from)} to Node ${labelForKey(to)}, ${latency} ms in flight`, context, detail,
    ].filter(Boolean).join(" · ");
    const row = element("tr", `log-row ${messageClass(event)}`);
    row.title = title;
    row.dataset.request = request_id;
    if (request?.context) row.dataset.context = request.context;
    row.append(
      time(),
      cell("log-kind", highlightButton(kind.toLowerCase(), title)),
      cell("log-source", labelForKey(from)),
      cell("log-target", labelForKey(to)),
      cell("log-context", context),
      cell("log-detail", detail),
      cell("log-latency", `${latency} ms`),
    );
    linkToRing(row, { keys: [from, to] });
    publish(row);
  }

  // Nothing arrives when a request times out, so mark the request itself.
  function timeout({ request_id, duration }) {
    const row = list.querySelector(`[data-request="${request_id}"]:not(.is-reply)`);
    if (!row) return;
    row.classList.add("is-lost");
    row.querySelector(".log-latency").textContent = "timeout";
    row.title += ` · timed out after ${duration} ms`;
    row.querySelector("button").setAttribute("aria-label", `Highlight ${row.title}`);
  }

  // A row for something other than a message, like a node change or a result.
  function note(text, { keys = [], failed = false } = {}) {
    const row = element("tr", `log-note${failed ? " is-error" : ""}`);
    const content = cell("", keys.length ? highlightButton(text, text) : text);
    // Some layouts hide the time or detail column, so keep those cells separate.
    content.colSpan = 4;
    row.append(time(), content, cell("log-detail", ""), cell("log-latency", ""));
    if (keys.length) linkToRing(row, { keys });
    publish(row);
  }

  function announce(text, options) {
    note(text, options);
    announcement.textContent = text;
  }

  function node({ change, node: { key }, bootstrap }) {
    const text = `Node ${labelForKey(key)} ${change}${bootstrap ? ` through ${labelForKey(bootstrap)}` : ""}`;
    (change === "stopped" ? announce : note)(text, { keys: [key] });
  }

  function result(action, name, outcome) {
    // An operation can fail before a node starts it.
    const keys = outcome.source ? [outcome.source] : [];
    const via = keys.map((key) => ` via Node ${labelForKey(key)}`).join("");
    const failed = Boolean(outcome.error || outcome.conflict);
    announce(`${action}${via} · ${describeResult(action, name, outcome)}`, { keys, failed });
  }

  function error(text) {
    announce(text, { failed: true });
  }

  function pair(requestId, on) {
    for (const row of list.querySelectorAll(`[data-request="${requestId}"]`)) {
      row.classList.toggle("is-paired", on);
    }
  }

  return { message, timeout, node, result, error, pair, reset };
}
