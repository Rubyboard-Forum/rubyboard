(() => {
  const thread = document.querySelector("[data-reading-place]");
  const token = document.querySelector('meta[name="csrf-token"]')?.content;
  if (!thread || !token || !window.IntersectionObserver) return;

  // Send all posts reached on this page so reading an earlier one can close
  // a gap, even if an earlier batch is still in flight on a slow connection.
  const seen = new Set();
  const visible = new Map();
  let batch, retry = 0;
  function flush() {
    clearTimeout(batch);
    batch = null;
    if (!seen.size) return;
    fetch(thread.dataset.readingPlace, {
      method: "PATCH", credentials: "same-origin", mode: "same-origin", keepalive: true,
      headers: {"X-CSRF-Token": token, "Content-Type": "application/json", "Accept": "application/json"},
      body: JSON.stringify({posts: [...seen], revision: thread.dataset.revision})
    }).then(response => {
      if (response.status >= 500) throw new Error("Read position unavailable");
      retry = 0;
    }).catch(() => {
      if (!batch && !document.hidden && retry++ < 2) batch = setTimeout(flush, 1500 * retry);
    });
  }

  // Four short posts can fit on one phone screen. Give each a turn.
  // A sliver of the preceding post above a permalink doesn't count.
  const ends = [...thread.querySelectorAll("[data-post-end]")];
  let active, dwell;

  function reached(node) {
    visible.delete(node);
    observer.unobserve(node);
    seen.add(node.dataset.postEnd);
    if (!batch) batch = setTimeout(flush, 280);
  }

  function consider() {
    const next = ends.find(node => visible.has(node));
    if (active === next) return;
    clearTimeout(dwell);
    active = next;
    if (!next) return;
    const message = next.closest("article").querySelector(".body");
    const length = message?.textContent.trim().length || 0;
    const delay = Math.min(8500, Math.max(2200, length * 28));
    dwell = setTimeout(() => {
      if (document.hidden || !visible.has(next)) return;
      reached(next);
      consider();
    }, delay);
  }

  const observer = new IntersectionObserver(entries => {
    for (const {target, isIntersecting, boundingClientRect: rect, time} of entries) {
      if (document.hidden) continue;
      if (isIntersecting) {
        const height = target.closest("article").getBoundingClientRect().height;
        if (rect.top >= Math.min(80, height / 2)) visible.set(target, time);
      } else {
        // During a steady scroll only the current post passes the top edge.
        // Jumping to the composer can move a whole screenful past it at once.
        if (target === active && rect.bottom < 0 && rect.bottom >= -160 &&
            time - visible.get(target) >= 900) reached(target);
        visible.delete(target);
      }
    }
    consider();
  });
  function visibility() {
    observer.disconnect();
    observer.takeRecords();
    visible.clear();
    consider();
    if (document.hidden) {
      if (batch) flush();
    } else {
      for (const node of ends) if (!seen.has(node.dataset.postEnd)) observer.observe(node);
    }
  }
  window.addEventListener("hashchange", visibility);
  document.addEventListener("visibilitychange", visibility);
  window.addEventListener("pagehide", () => { if (batch) flush(); });
  visibility();
})();
