(() => {
  const form = document.getElementById("installation");
  if (!form || !window.fetch || !window.TextEncoder) return;

  const fields = form.elements;
  const pages = Array.from(form.querySelectorAll("section"));
  const steps = Array.from(form.querySelectorAll("ol li"));
  const error = document.getElementById("step-error");
  const status = document.getElementById("setup-status");
  const preview = document.getElementById("board-preview");
  const tagline = document.getElementById("tagline-preview");
  const defaultTagline = tagline.textContent;
  const messages = form.dataset;
  let page = 0;
  let checking = false;

  function updateTitle() {
    const name = page && fields.board_name.value.trim();
    preview.textContent = name || "RubyBoard";
    preview.classList.toggle("long", preview.textContent.length > 14);
    tagline.textContent = name ? fields.tagline.value.trim() : defaultTagline;
  }

  function show(index, focus = true) {
    page = index;
    error.hidden = true;
    fields.previous.hidden = page === 0;
    fields.next.hidden = page === pages.length - 1;
    fields.finish.hidden = !fields.next.hidden;
    pages.forEach((section, i) => {
      section.hidden = i !== page;
      steps[i].removeAttribute("aria-current");
      steps[i].classList.toggle("done", i < page);
    });
    steps[page].setAttribute("aria-current", "step");
    updateTitle();
    if (focus) pages[page].querySelector("h2").focus();
  }

  function invalid(field, message) {
    error.textContent = message;
    error.hidden = false;
    field.setAttribute("aria-invalid", "true");
    field.setAttribute("aria-errormessage", error.id);
    field.focus();
  }

  function validPage() {
    for (const field of pages[page].querySelectorAll("input")) {
      if (!field.reportValidity()) return false;
      if (field.required && !field.value.trim()) {
        invalid(field, messages.blank);
        return false;
      }
    }
    if (fields.finish.hidden) return true;
    if (new TextEncoder().encode(fields.password.value).length > 72) {
      invalid(fields.password, messages.tooLong);
      return false;
    }
    if (fields.password.value !== fields.password_confirmation.value) {
      invalid(fields.password_confirmation, messages.mismatch);
      return false;
    }
    return true;
  }

  async function checkCode() {
    checking = true;
    fields.token.readOnly = true;
    fields.next.disabled = true;
    status.textContent = messages.checking;
    const controller = new AbortController();
    const timeout = setTimeout(() => controller.abort(), 12000);
    try {
      // Only the code goes to the preflight endpoint, even after going back.
      const response = await fetch(messages.verify, {
        method: "POST",
        headers: { "X-CSRF-Token": document.querySelector("meta[name=csrf-token]")?.content || "" },
        body: new URLSearchParams({ token: fields.token.value }),
        signal: controller.signal,
        redirect: "error"
      });
      if (response.status === 204) show(1);
      else if (response.status === 429) invalid(fields.token, messages.limited);
      else if ([404, 422].includes(response.status)) invalid(fields.token, messages.invalidCode);
      else invalid(fields.token, messages.retry);
    } catch {
      invalid(fields.token, messages.retry);
    } finally {
      clearTimeout(timeout);
      status.textContent = "";
      fields.token.readOnly = false;
      fields.next.disabled = false;
      checking = false;
    }
  }

  form.addEventListener("input", event => {
    error.hidden = true;
    event.target.removeAttribute("aria-invalid");
    event.target.removeAttribute("aria-errormessage");
    if (page === 1) updateTitle();
  });
  fields.previous.addEventListener("click", () => show(page - 1));
  form.addEventListener("submit", event => {
    if (checking || !validPage()) return event.preventDefault();
    if (!fields.finish.hidden) return;
    event.preventDefault();
    if (page === 0) checkCode();
    else show(page + 1);
  });

  // Plain HTML shows every section and submits directly to the installer.
  form.noValidate = true;
  form.classList.add("wizard");
  show(0, false);
})();
