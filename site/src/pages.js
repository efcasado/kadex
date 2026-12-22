// GitHub Pages serves the first document without Popcorn's isolation headers.
// A newly active worker can supply them on the next navigation.
export async function enableIsolation() {
  // Chromium can discard history.state when switching to an isolated document.
  const key = "kadex.isolationReload";
  const reloaded = sessionStorage.getItem(key);
  sessionStorage.removeItem(key);
  if (window.crossOriginIsolated) return true;
  if (reloaded) throw new Error("This browser could not enable cross-origin isolation. Try another browser.");

  const workers = navigator.serviceWorker;
  const message = "Allow service workers for this site and reload to start the playground.";
  if (!workers) throw new Error(message);

  const base = import.meta.env.BASE_URL;
  let timer;
  try {
    const timeout = new Promise((_, reject) => {
      timer = setTimeout(reject, 15_000);
    });
    const registration = await Promise.race([
      workers.register(`${base}isolation.js`).then(() => workers.ready),
      timeout,
    ]);
    if (registration.scope !== new URL(base, location.origin).href) throw new Error(message);
  } catch (cause) {
    throw new Error(message, { cause });
  } finally {
    clearTimeout(timer);
  }

  sessionStorage.setItem(key, "1");
  location.reload();
  return false;
}
