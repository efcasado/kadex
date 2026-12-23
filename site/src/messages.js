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
