// Backdrop time controller. Injected at document start into every wallpaper page, so any page that
// animates with requestAnimationFrame can be paused, frame-rate capped and recorded frame by frame
// without knowing anything about Backdrop.
(() => {
  if (window.__backdrop) return;
  const realRAF = window.requestAnimationFrame.bind(window);
  const realNow = performance.now.bind(performance);
  const realDateNow = Date.now;
  const realHidden = Object.getOwnPropertyDescriptor(Document.prototype, "hidden");

  let offset = 0;          // real ms the page clock has been held back by pauses
  let paused = false, pausedAt = 0;
  let manual = false, manualT = 0;   // recording: the clock only moves when step() is called
  let fps = 0, lastFire = -1e9;
  let scheduled = false, nextId = 1;
  const cbs = new Map();

  const now = () => manual ? manualT : paused ? pausedAt : realNow() - offset;
  Object.defineProperty(performance, "now", { value: now, configurable: true });
  Date.now = () => realDateNow() - (realNow() - now());
  Object.defineProperty(document, "hidden", { configurable: true, get: () => manual ? false : realHidden.get.call(document) });
  Object.defineProperty(document, "visibilityState", { configurable: true, get: () => document.hidden ? "hidden" : "visible" });

  function fire(t) {
    const list = [...cbs.values()];
    cbs.clear();
    for (const cb of list) { try { cb(t); } catch (e) { console.error(e); } }
  }
  function tick() {
    scheduled = false;
    if (paused || manual || cbs.size === 0) return;
    const r = realNow();
    if (fps > 0 && r - lastFire < 1000 / fps - 2) { schedule(); return; }
    lastFire = r;
    fire(now());
  }
  function schedule() {
    if (scheduled || paused || manual) return;
    scheduled = true;
    realRAF(tick);
  }
  window.requestAnimationFrame = cb => { const id = nextId++; cbs.set(id, cb); schedule(); return id; };
  window.cancelAnimationFrame = id => { cbs.delete(id); };

  window.__backdrop = {
    pause(p) {
      if (p && !paused) { pausedAt = now(); paused = true; }
      else if (!p && paused) { offset = realNow() - pausedAt; paused = false; schedule(); }
    },
    setFps(f) { fps = Math.max(0, +f || 0); },
    beginManual() { manualT = now(); manual = true; },
    step(ms) { manualT += ms; fire(manualT); return cbs.size; },
  };
})();
