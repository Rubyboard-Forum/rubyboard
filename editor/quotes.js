// Store the ordered selection in the same form as the draft. The server
// fetches those posts again at insertion time, including on another page.
window.RubyBoardQuotes = function({form, body, getEditor, messages, changed, save, report, warn}) {
  const tray = document.querySelector(".quote-tray");
  const fields = form.querySelector(".quote-picks");
  if (!tray || !fields) return;
  const add = tray.querySelector("#add-quotes");
  const clear = tray.querySelector("#clear-quotes");
  const list = document.createElement("span");
  list.className = "quote-numbers";
  tray.prepend(list);
  const boxes = [...document.querySelectorAll(".multi-quote input")];
  const article = el => el.closest("article[id^='post-']");
  const postId = el => article(el).id.slice(5);
  const selected = () => [...fields.querySelectorAll("input")];
  const ids = () => selected().map(field => field.value);
  const status = document.createElement("span");
  status.setAttribute("role", "status");
  tray.append(status);

  function refresh() {
    const current = ids();
    for (const box of boxes) box.checked = current.includes(postId(box));
    tray.hidden = current.length === 0;
    add.textContent = messages.quote_selected.replace("%{count}", current.length);
    status.textContent = "";
    list.replaceChildren();
    for (const field of selected()) {
      const button = document.createElement("button");
      button.type = "button";
      button.className = "text-action";
      button.textContent = "#" + field.dataset.number + " ×";
      button.title = messages.remove_quote + " #" + field.dataset.number;
      button.setAttribute("aria-label", button.title);
      button.onclick = () => {
        field.remove();
        remember();
        (tray.hidden ? body : add).focus();
      };
      list.append(button);
    }
  }

  function remember() {
    refresh();
    changed();
    save();
  }

  function choose(box) {
    const id = postId(box);
    if (!box.checked) {
      selected().find(field => field.value === id)?.remove();
    } else {
      if (selected().length >= Number(fields.dataset.limit)) {
        box.checked = false;
        status.textContent = messages.quote_max;
        return;
      }
      const field = document.createElement("input");
      field.type = "hidden";
      field.name = "quote_ids[]";
      field.value = id;
      const number = article(box).querySelector(".post-corner a:last-child")?.textContent.match(/#(\d+)/);
      field.dataset.number = box.dataset.number || number?.[1] || id;
      fields.append(field);
    }
    remember();
  }

  function insert(quotations) {
    const editor = getEditor();
    if (editor) {
      if (!editor.quote(quotations)) return false;
    } else {
      const separator = !body.value || body.value.endsWith("\n\n") ? "" : body.value.endsWith("\n") ? "\n" : "\n\n";
      const next = body.value + separator + quotations.join("");
      if (next.length > body.maxLength) {
        report(messages.quote_limit, true);
        return false;
      }
      body.value = next;
      body.setSelectionRange(next.length, next.length);
      changed();
      body.focus({preventScroll: true});
      body.scrollTop = body.scrollHeight;
    }
    form.scrollIntoView({block: "nearest"});
    return true;
  }

  async function fetchQuotes(requested) {
    const data = new FormData();
    data.set("intent", "quotes");
    for (const id of requested) data.append("quote_ids[]", id);
    const controller = new AbortController();
    const timeout = setTimeout(() => controller.abort(), 12000);
    try {
      const response = await fetch(form.action, {
        method: "POST", body: data, credentials: "same-origin", redirect: "error", signal: controller.signal,
        headers: {"X-CSRF-Token": document.querySelector('meta[name="csrf-token"]').content, Accept: "application/json"}
      });
      if (!response.ok) throw Error();
      return (await response.json()).quotes;
    } finally {
      clearTimeout(timeout);
    }
  }

  add.onclick = async () => {
    const requested = ids();
    if (!requested.length || add.disabled) return;
    status.textContent = messages.quote_wait;
    add.disabled = true;
    try {
      const quotes = await fetchQuotes(requested);
      if (requested.join() !== ids().join()) return; // A selection changed in flight.
      status.textContent = "";
      if (quotes.map(quote => quote.id).join() !== requested.join()) {
        for (const field of selected()) if (!quotes.some(quote => quote.id === field.value)) field.remove();
        remember();
        warn(messages.selection_changed);
        status.textContent = messages.selection_changed;
        return;
      }
      if (!insert(quotes.map(quote => quote.source))) {
        status.textContent = messages.quote_limit;
        return;
      }
      fields.replaceChildren();
      remember();
    } catch {
      status.textContent = messages.quote_failed;
    } finally {
      add.disabled = false;
    }
  };
  clear.onclick = () => { fields.replaceChildren(); remember(); };
  for (const box of boxes) {
    box.parentElement.hidden = false;
    box.onchange = () => choose(box);
  }
  refresh();

  // Capture before the browser moves the selection to the Quote link.
  function excerpt(link) {
    const selection = document.getSelection();
    const message = article(link).querySelector(".body");
    if (selection?.isCollapsed || !message?.contains(selection?.anchorNode) ||
        !message.contains(selection.focusNode)) return "";
    return selection.toString().trim();
  }
  for (const link of document.querySelectorAll(".quote-post")) {
    link.title ||= messages.quote_selection;
    let snippet = "";
    link.addEventListener("pointerdown", () => { snippet = excerpt(link); });
    link.addEventListener("click", async event => {
      if (event.ctrlKey || event.metaKey || event.shiftKey || event.altKey) return;
      event.preventDefault();
      if (add.disabled) return;
      const text = event.detail ? snippet || excerpt(link) : excerpt(link);
      snippet = "";
      const id = postId(link);
      add.disabled = true;
      link.setAttribute("aria-busy", "true");
      try {
        const [quote] = await fetchQuotes([id]);
        if (!quote || quote.id !== id) {
          warn(messages.selection_changed);
          return;
        }
        let source = quote.source;
        if (text) {
          const first = source.split("\n")[0];
          source = first + "\n" + text.split(/\r?\n/).map(line => "> " + line).join("\n") + "\n\n";
        }
        if (!insert([source])) return;
        selected().find(field => field.value === id)?.remove();
        remember();
      } catch {
        warn(messages.quote_failed);
      } finally {
        link.removeAttribute("aria-busy");
        add.disabled = false;
      }
    });
  }

  form.addEventListener("submit", event => {
    if (event.submitter?.value !== "publish") return;
    if (add.disabled) {
      event.preventDefault();
      event.stopImmediatePropagation();
      return warn(messages.quote_wait);
    }
    if (!selected().length) return;
    event.preventDefault();
    event.stopImmediatePropagation();
    warn(messages.choose_quotes);
    status.textContent = messages.choose_quotes;
    add.focus();
  }, true);
};
