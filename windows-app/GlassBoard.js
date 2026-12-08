if (window !== window.top || location.origin !== boardOrigin) return;

document.addEventListener("DOMContentLoaded", () => {
  document.title = "I\u2019s hole";
}, { once: true });

const nativeWindow = window.chrome.webview;
const browserFetch = window.fetch.bind(window);
const pending = new Map();
let nextRequest = 0;
let detached = false;

nativeWindow.addEventListener("message", ({ data }) => {
  if (!data || !data.state) return;
  detached = data.state.detached;
  document.documentElement?.classList.toggle("glassboard-detached", detached);
  const reply = pending.get(data.id);
  if (reply) {
    pending.delete(data.id);
    reply(data.state);
  } else if (typeof window.setNativeState === "function") {
    window.setNativeState(data.state);
  }
});

// Fulfil the existing toolbar's Windows bridge requests inside the native host.
window.fetch = (input, options) => {
  if (typeof input !== "string" || !input.startsWith("http://127.0.0.1:18765/")) {
    return browserFetch(input, options);
  }
  const url = new URL(input);
  const action = url.pathname === "/state" ? "state"
    : url.pathname === "/cmd" ? url.searchParams.get("action") : null;
  if (!["state", "toggleMode", "toggleFloat", "openSettings", "switchHost", "takeoverHost"].includes(action)) {
    return browserFetch(input, options);
  }
  const id = ++nextRequest;
  let wire = `${action}:${id}`;
  if (action === "switchHost") {
    const target = url.searchParams.get("url") || "";
    wire = `${action}:${id}:${encodeURIComponent(target)}`;
  } else if (action === "takeoverHost") {
    const src = url.searchParams.get("sourceUrl") || "";
    const key = url.searchParams.get("sourceKey") || "";
    wire = `${action}:${id}:${encodeURIComponent(src)}:${encodeURIComponent(key)}`;
  }
  return new Promise((resolve, reject) => {
    const timeout = setTimeout(() => {
      pending.delete(id);
      reject(new Error("GlassBoard window did not reply"));
    }, 15000);
    pending.set(id, state => {
      clearTimeout(timeout);
      resolve(new Response(JSON.stringify(state), { headers: { "Content-Type": "application/json" } }));
    });
    nativeWindow.postMessage(wire);
  });
};

function applyGlass() {
  const root = document.documentElement;
  if (!root) return false;
  root.classList.add("glassboard-window");
  root.classList.toggle("glassboard-acrylic", acrylic);
  const style = document.createElement("style");
  style.textContent = glassCss;
  (document.head || root).append(style);
  return true;
}

if (!applyGlass()) {
  const observer = new MutationObserver(() => {
    if (applyGlass()) observer.disconnect();
  });
  observer.observe(document, { childList: true });
}

function resizeEdge(event) {
  const inset = 6;
  const left = event.clientX < inset;
  const right = event.clientX >= window.innerWidth - inset;
  const top = event.clientY < inset;
  const bottom = event.clientY >= window.innerHeight - inset;
  if (top) return left ? 13 : right ? 14 : 12;
  if (bottom) return left ? 16 : right ? 17 : 15;
  return left ? 10 : right ? 11 : 0;
}

const edgeCursors = {
  10: "ew-resize", 11: "ew-resize", 12: "ns-resize", 15: "ns-resize",
  13: "nwse-resize", 17: "nwse-resize", 14: "nesw-resize", 16: "nesw-resize",
};

document.addEventListener("mousemove", event => {
  if (!document.documentElement) return;
  document.documentElement.style.setProperty(
    "--glassboard-edge-cursor", detached ? edgeCursors[resizeEdge(event)] || "auto" : "auto"
  );
});

let drag = null;
document.addEventListener("pointerdown", event => {
  if (!detached || event.button !== 0 || document.querySelector(".overlay.show")) return;
  const hit = resizeEdge(event) || (event.target.closest("#dragArea") ? 2 : 0);
  if (!hit) return;
  event.preventDefault();
  drag = { id: event.pointerId, x: event.screenX, y: event.screenY };
  document.documentElement.setPointerCapture(event.pointerId);
  nativeWindow.postMessage(`drag-start:${hit}`);
}, true);

document.addEventListener("pointermove", event => {
  if (drag?.id !== event.pointerId) return;
  const x = Math.round(event.screenX - drag.x);
  const y = Math.round(event.screenY - drag.y);
  nativeWindow.postMessage(`drag:${x}:${y}`);
});

function endDrag(event) {
  if (drag?.id !== event.pointerId) return;
  drag = null;
  nativeWindow.postMessage("drag-end");
}

document.addEventListener("pointerup", endDrag);
document.addEventListener("pointercancel", endDrag);
document.addEventListener("lostpointercapture", endDrag);
