import { element } from "./dom.js";
import { messageClass } from "./messages.js";
import { shortId } from "./ring.js";
import { describeResult } from "./store.js";

const LOG_SIZE = 200;
// The page slows down with this many rows, so most of them wait in memory
// until a filter asks for them.
const HISTORY_SIZE = 2000;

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

export function createEventLog({ list, scroller, announcement, labelForKey, nameOf, linkToRing, clearHighlight }) {
  // The message or node change behind each row that a filter can hide.
  const rowEvents = new WeakMap();
  // Every row, oldest first.
  let history = [];
  let shows = () => true;
  let startedAt = performance.now();

  function reset() {
    history = [];
    list.replaceChildren();
    scroller.scrollTop = 0;
    announcement.textContent = "";
    startedAt = performance.now();
  }

  // Results and errors always show.
  function isListed(row) {
    return !rowEvents.has(row) || shows(rowEvents.get(row));
  }

  function filter(predicate) {
    shows = predicate;
    const rows = history.filter(isListed).slice(-LOG_SIZE).reverse();
    for (const row of rows) row.classList.remove("is-new");
    list.replaceChildren(...rows);
    scroller.scrollTop = 0;
  }

  function drop(row) {
    if (row.classList.contains("is-highlighted")) clearHighlight();
    row.remove();
  }

  function publish(row) {
    history.push(row);
    if (history.length > HISTORY_SIZE) drop(history.shift());
    if (!isListed(row)) return;
    row.classList.add("is-new");
    list.prepend(row);
    // Hold older rows still while someone reads them.
    if (scroller.scrollTop > 0) scroller.scrollTop += row.offsetHeight;
    if (list.childElementCount > LOG_SIZE) drop(list.lastElementChild);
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
    rowEvents.set(row, event);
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
    const row = history.findLast((row) => row.dataset.request === String(request_id) && !row.classList.contains("is-reply"));
    if (!row) return;
    row.classList.add("is-lost");
    row.querySelector(".log-latency").textContent = "timeout";
    row.title += ` · timed out after ${duration} ms`;
    row.querySelector("button").setAttribute("aria-label", `Highlight ${row.title}`);
  }

  // A row for something other than a message, like a node change or a result.
  function note(text, { keys = [], failed = false, event } = {}) {
    const row = element("tr", `log-note${failed ? " is-error" : ""}`);
    const content = cell("", keys.length ? highlightButton(text, text) : text);
    // Some layouts hide the time or detail column, so keep those cells separate.
    content.colSpan = 4;
    row.append(time(), content, cell("log-detail", ""), cell("log-latency", ""));
    if (keys.length) linkToRing(row, { keys });
    if (event) rowEvents.set(row, event);
    publish(row);
  }

  function announce(text, options) {
    note(text, options);
    announcement.textContent = text;
  }

  function node(event) {
    const { change, node: { key }, bootstrap } = event;
    const text = `Node ${labelForKey(key)} ${change}${bootstrap ? ` through ${labelForKey(bootstrap)}` : ""}`;
    (change === "stopped" ? announce : note)(text, { keys: [key], event });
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

  return { message, timeout, node, result, error, pair, filter, reset };
}
