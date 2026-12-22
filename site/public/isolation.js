// Only the playground document and its workers need isolation. Leave assets,
// other projects on this origin and the browser's HTTP cache alone.
self.addEventListener("fetch", (event) => {
  const { request } = event;
  if (!request.url.startsWith(self.registration.scope)) return;
  if (request.mode !== "navigate" && request.destination !== "worker") return;

  event.respondWith(isolate(request));
});

async function isolate(request) {
  const response = await fetch(request);
  if (!response.ok || !response.url.startsWith(self.registration.scope)) return response;

  const headers = new Headers(response.headers);
  headers.set("Cross-Origin-Opener-Policy", "same-origin");
  headers.set("Cross-Origin-Embedder-Policy", "require-corp");
  return new Response(response.body, {
    status: response.status,
    statusText: response.statusText,
    headers,
  });
}
