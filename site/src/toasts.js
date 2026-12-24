import { element } from "./dom.js";

// More would cover the controls on a phone.
const limit = () => (window.matchMedia("(max-width: 720px)").matches ? 1 : 3);

// The outcome of what the user just did. Results leave on their own, and
// failures stay until closed.
export function createToasts({ list, announcement }) {
  // Where the keyboard was before it reached the toasts.
  let origin = null;

  function close(toast) {
    const hadFocus = toast.contains(document.activeElement);
    toast.remove();
    if (hadFocus) (list.querySelector("button") ?? origin)?.focus({ preventScroll: true });
  }

  function show(text, { failed = false } = {}) {
    const toast = element("li", `toast${failed ? " is-error" : ""}`);
    const button = element("button", "toast-close");
    button.type = "button";
    button.setAttribute("aria-label", `Close: ${text}`);
    // The mouse leaves the focus where it was.
    button.addEventListener("mousedown", (event) => event.preventDefault());
    button.addEventListener("click", () => close(toast));
    toast.append(element("span", "toast-text", text), button);
    if (!failed) {
      // Keep the toast if the press selected some of its text.
      toast.addEventListener("click", () => {
        if (window.getSelection().isCollapsed) close(toast);
      });
      // The time on screen is an animation's delay, so that CSS can pause it.
      toast.addEventListener("animationend", ({ animationName }) => {
        if (animationName === "toast-out") close(toast);
      });
    }
    while (list.childElementCount >= limit()) {
      // A result never pushes out a failure, so it can be one too many.
      const oldest = list.querySelector(".toast:not(.is-error)") ?? (failed ? list.firstElementChild : null);
      if (!oldest) break;
      close(oldest);
    }
    list.append(toast);
    announcement.textContent = text;
  }

  function error(text) {
    show(text, { failed: true });
  }

  function clear() {
    list.replaceChildren();
    announcement.textContent = "";
  }

  list.addEventListener("focusin", ({ relatedTarget }) => {
    if (!list.contains(relatedTarget)) origin = relatedTarget;
  });
  document.addEventListener("selectionchange", () => {
    const { isCollapsed, anchorNode } = window.getSelection();
    list.classList.toggle("is-held", !isCollapsed && list.contains(anchorNode));
  });
  // Using a toast doesn't close an open popover.
  for (const event of ["pointerdown", "focusin"]) list.addEventListener(event, (e) => e.stopPropagation());

  return { show, error, clear };
}
