import { element } from "./dom.js";
import { messageClass } from "./messages.js";
import { shortId } from "./ring.js";

const LOG_SIZE = 200;
// The page slows down with this many rows, so most of them wait in memory
// until a filter asks for them.
const HISTORY_SIZE = 2000;

// Local time on a 24-hour clock, such as 20:36:05.123.
const clock = new Intl.DateTimeFormat("en-GB", {
  hour: "2-digit", minute: "2-digit", second: "2-digit", fractionalSecondDigits: 3,
});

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

  function reset() {
    history = [];
    list.replaceChildren();
    scroller.scrollTop = 0;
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

  // Phones hide the milliseconds.
  function time() {
    const [seconds, milliseconds] = clock.format(new Date()).split(".");
    const td = cell("log-time", seconds);
    td.append(element("span", "log-milliseconds", `.${milliseconds}`));
    return td;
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
    );
    linkToRing(row, { keys: [from, to] });
    publish(row);
  }

  // Nothing arrives when a request times out, so mark the request itself.
  function timeout({ request_id, duration }) {
    const row = history.findLast((row) => row.dataset.request === String(request_id) && !row.classList.contains("is-reply"));
    if (!row) return;
    row.classList.add("is-lost");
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
