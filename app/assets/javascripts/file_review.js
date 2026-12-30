// Reviewing a package or a discussion import must keep the original file
// input. Both endpoints also return a normal page without JavaScript.
(() => {
  const panel = document.querySelector("[data-file-review]");
  if (!panel || !window.fetch || !window.FormData || !window.DOMParser) return;

  panel.addEventListener("submit", async event => {
    const form = event.target;
    if (form.dataset.preview !== "true") return;
    event.preventDefault();
    if (form.hasAttribute("aria-busy")) return;

    const status = form.querySelector('[role="status"]');
    const file = form.elements.package;
    const body = new FormData(form);
    const controls = Array.from(form.elements);
    controls.forEach(control => { control.disabled = true; });
    form.setAttribute("aria-busy", "true");
    status.textContent = status.dataset.checking;
    try {
      const result = await fetch(form.action, {
        method: "POST",
        body,
        headers: { "Accept": "text/html", "X-Requested-With": "XMLHttpRequest" },
        credentials: "same-origin", mode: "same-origin", redirect: "error"
      });
      if (!result.ok && ![422, 429].includes(result.status)) throw new Error("Cannot review");
      const page = new DOMParser().parseFromString(await result.text(), "text/html");
      const preview = page.querySelector("[data-file-review]");
      const replacement = preview?.querySelector("input[type=file]");
      if (!replacement) throw new Error("Cannot review");

      // An unchanged File object never goes into localStorage, a cookie or a URL.
      replacement.replaceWith(file);
      preview.querySelector("[data-reselect]")?.remove();
      panel.replaceChildren(...preview.childNodes);
      (panel.querySelector('[role="alert"]') || panel.querySelector("h2")).focus();
    } catch {
      status.textContent = status.dataset.error;
      // Use the ordinary server-rendered form for the next attempt.
      form.dataset.preview = "false";
    } finally {
      controls.forEach(control => { control.disabled = false; });
      form.removeAttribute("aria-busy");
    }
  });
})();
