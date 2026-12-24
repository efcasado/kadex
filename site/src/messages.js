const REPLIES = ["PONG", "NODES", "VALUE", "ACCEPTED", "EXISTS", "DELETED", "REFUSED"];
// Enough for every request in flight, even while a full ring joins.
const REMEMBERED_REQUESTS = 1000;

export function isReply(kind) {
  return REPLIES.includes(kind);
}

// A reply only carries its request's ID. This adds the request it answers, so
// both can share a color and a context.
export function createRequestTracker() {
  const requests = new Map();

  return (event) => {
    if (isReply(event.kind)) return { ...event, request: requests.get(event.request_id) };
    requests.set(event.request_id, event);
    if (requests.size > REMEMBERED_REQUESTS) requests.delete(requests.keys().next().value);
    return { ...event, request: event };
  };
}

export function messageClass({ kind, request }) {
  return `kind-${request?.kind.toLowerCase() ?? "other"}${isReply(kind) ? " is-reply" : ""}`;
}

// Whether a message is about the node or key in the center, if there is one,
// and of the kind picked in the legend. A reply counts as its request. A node's
// change only shows without a filter, or with that node in the center.
export function isShown(event, { node = null, key = null, kind = null }) {
  if (event.change) return node === null ? key === null && kind === null : event.node.key === node;
  const { from, to, request } = event;
  if (kind !== null && request?.kind.toLowerCase() !== kind) return false;
  if (node !== null) return from === node || to === node;
  return key === null || request?.target_id === key;
}
