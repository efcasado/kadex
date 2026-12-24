import { element } from "./dom.js";
import { messageClass } from "./messages.js";
import { shortId } from "./ring.js";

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

export function createEventLog({ list, scroller, labelForKey, nameOf, linkToRing, clearHighlight }) {
  // The message behind each row, for the filter.
  const rowEvents = new WeakMap();
  // Every row, oldest first.
  let history = [];
  let shows = () => true;
  let startedAt = performance.now();

  function reset() {
    history = [];
    list.replaceChildren();
    scroller.scrollTop = 0;
    startedAt = performance.now();
  }

  function filter(predicate) {
    shows = predicate;
    const rows = history.filter((row) => shows(rowEvents.get(row))).slice(-LOG_SIZE).reverse();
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
    if (!shows(rowEvents.get(row))) return;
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

  function pair(requestId, on) {
    for (const row of list.querySelectorAll(`[data-request="${requestId}"]`)) {
      row.classList.toggle("is-paired", on);
    }
  }

  return { message, timeout, pair, filter, reset };
}
