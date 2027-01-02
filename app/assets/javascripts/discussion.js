(() => {
  const selector = 'details[name="discussion-menu"]';
  const openMenu = () => document.querySelector(selector + "[open]");
  document.addEventListener("click", event => {
    const menu = openMenu();
    if (menu && !menu.contains(event.target)) menu.open = false;
  });
  document.addEventListener("keydown", event => {
    const menu = openMenu();
    if (menu && event.key === "Escape") {
      menu.open = false;
      menu.querySelector("summary").focus();
    }
  });

  // Keep the search form and a full results page available without JavaScript.
  const form = document.querySelector("[data-find-in-topic]");
  if (form) {
    const input = form.elements.q;
    const matches = form.querySelector(".topic-matches");
    const status = form.querySelector("[role=status]");
    const more = form.querySelector("[data-all-results]");
    let timer, request;
    form.closest("details").addEventListener("toggle", event => {
      if (event.target.open) input.focus({preventScroll:true});
    });
    function clear() {
      request?.abort();
      clearTimeout(timer);
      more.hidden = true;
      status.textContent = "";
      matches.replaceChildren();
    }
    function result(hit) {
      const link = document.createElement("a");
      link.href = hit.path;
      const name = document.createElement("strong");
      name.textContent = hit.author;
      const text = document.createElement("span");
      text.textContent = hit.excerpt;
      link.append(name, text);
      return link;
    }
    async function find() {
      clear();
      if (!input.value.trim()) return;
      const url = new URL(form.action);
      url.search = new URLSearchParams(new FormData(form));
      more.href = url.href;
      status.textContent = form.dataset.waiting;
      const controller = new AbortController();
      request = controller;
      try {
        const response = await fetch(url, {headers: {Accept: "application/json"},
          cache: "no-store", mode: "same-origin", redirect: "error", signal: controller.signal});
        if (!response.ok) throw new Error("Search is unavailable");
        const data = await response.json();
        if (controller.signal.aborted) return;
        status.textContent = data.count ? data.label : form.dataset.empty;
        matches.replaceChildren(...data.matches.map(result));
        more.hidden = data.matches.length === data.count;
      } catch {
        if (controller.signal.aborted) return;
        status.textContent = form.dataset.failed;
        more.hidden = false;
      }
    }
    input.addEventListener("input", () => { clear(); timer = setTimeout(find, 320); });
    form.addEventListener("submit", event => { event.preventDefault(); find(); });
  }

  const token = document.querySelector('meta[name="csrf-token"]')?.content;
  if (!token) return;
  let timeout;
  document.addEventListener("submit", async event => {
    const form = event.target;
    if (!form.matches(".save-reply-form")) return;
    event.preventDefault();
    const button = form.querySelector(".save-reply");
    const status = document.querySelector(".save-status");
    if (button.disabled) return;
    button.disabled = true;
    try {
      const response = await fetch(form.action, {
        method: form.elements._method.value.toUpperCase(), headers: {"X-CSRF-Token": token, Accept: "application/json"},
        mode: "same-origin", redirect: "error"
      });
      if (!response.ok) throw new Error("Save failed");
      const {saved, notice} = await response.json();
      form.elements._method.value = saved ? "delete" : "put";
      button.title = saved ? button.dataset.unsave : button.dataset.save;
      button.setAttribute("aria-label", button.title);
      button.setAttribute("aria-pressed", saved);
      button.querySelector(".reply-state").textContent = saved ? button.dataset.on : button.dataset.off;
      status.textContent = notice;
    } catch {
      status.textContent = button.dataset.error;
    } finally {
      button.disabled = false;
      clearTimeout(timeout);
      timeout = setTimeout(() => { status.textContent = ""; }, 3200);
    }
  });
})();
