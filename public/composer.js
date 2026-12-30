// The same form also previews, saves and publishes with JavaScript disabled.
(() => {
  const form = document.getElementById("composer");
  if (!form) return;
  const messages = JSON.parse(form.dataset.messages);

  const body = form.elements.body;
  const subject = form.elements.namedItem("body_title");
  const version = form.elements.draft_version;
  const status = form.querySelector(".draft-state");
  const preview = document.getElementById("preview");
  const previewButton = form.querySelector('[value="preview"]');
  const saveButton = form.querySelector('[value="save"]');
  const draft = { timer: null, saving: null, dirty: false, submitting: false, conflicted: false };

  const markup = form.elements.markup;
  const tools = form.querySelector(".format-tools");
  const picker = form.querySelector(".smiley-picker");
  const smileButton = tools.querySelector('[data-tool="smile"]');
  smileButton.setAttribute("aria-controls", "smilies");
  const help = form.querySelector(".format-help");
  const output = preview.querySelector(".body");
  const previewStatus = preview.querySelector(".preview-state");
  let nextPreview, request;
  const setPreviewButton = () => {
    previewButton.textContent = preview.hidden ? messages.preview : messages.hide_preview;
    previewButton.setAttribute("aria-expanded", String(!preview.hidden));
  };

  const mode = form.querySelector(".editor-mode");
  const sourceButton = mode.querySelector(".source-toggle");
  const visualButton = mode.querySelector(".visual-toggle");
  const warning = form.querySelector(".editor-warning");
  const warn = message => { warning.textContent = message; };
  const host = document.createElement("div");
  host.className = "visual-editor";
  host.hidden = true;
  body.after(host);
  const links = form.querySelector(".insert-link");
  const label = links.querySelector(".link-text");
  const url = links.querySelector(".link-url");
  const filter = picker.querySelector(".filter-smilies");
  const faces = [...picker.querySelectorAll("[data-smiley]")];
  const count = picker.querySelector(".smiley-count");
  const initial = form.querySelector(".initial-document");
  const original = body.defaultValue;
  const dialect = markup.value;
  let editor = null;
  let generation = 0;
  const focusMessage = () => editor ? editor.focus() : body.focus();

  let currentPack = "All";
  const packs = picker.querySelectorAll("[data-pack]");
  packs.forEach(btn => btn.onclick = () => {
    currentPack = btn.dataset.pack;
    packs.forEach(pack => pack.setAttribute("aria-pressed",String(pack === btn)));
    filter.value = "";
    filterFaces();
    picker.querySelector(".smiley-grid").scrollTop = 0;
  });
  function filterFaces() {
    const term = filter.value.trim().toLowerCase();
    for (const btn of faces) btn.hidden = (currentPack !== "All" && btn.dataset.set !== currentPack) || !btn.title.toLowerCase().includes(term);
    const matches = faces.filter(btn => !btn.hidden);
    for (const btn of faces) btn.tabIndex = btn === matches[0] ? 0 : -1;
    const total = matches.length;
    count.textContent = total === 1 ? messages.smiley_one : messages.smileys.replace("%{count}", total);
  }
  filter.addEventListener("input", filterFaces);
  filter.addEventListener("keydown", event => {
    if (event.isComposing || !["Enter", "ArrowDown"].includes(event.key)) return;
    event.preventDefault();
    const first = faces.find(b => !b.hidden);
    if (event.key === "Enter") first?.click();
    else first?.focus();
  });
  // Keep the entire smiley collection at one Tab stop, even after filtering.
  picker.querySelector(".smiley-grid").addEventListener("keydown", event => {
    const matches = faces.filter(btn => !btn.hidden);
    const index = matches.indexOf(event.target);
    if (index < 0) return;
    const row = matches.findIndex(btn => btn.offsetTop !== matches[0].offsetTop);
    const columns = row < 0 ? matches.length : row;
    let next;
    switch (event.key) {
      case "ArrowRight": next = index + 1; break;
      case "ArrowLeft": next = index - 1; break;
      case "ArrowUp": next = index - columns; break;
      case "ArrowDown": next = index + columns; break;
      case "Home": next = 0; break;
      case "End": next = matches.length - 1; break;
      default: return;
    }
    event.preventDefault();
    if (!matches[next]) return;
    event.target.tabIndex = -1;
    matches[next].tabIndex = 0;
    matches[next].focus();
  });
  picker.querySelector(".close-smilies").onclick = () => {showPicker(false);focusMessage();};
  let video = false;
  function openLink(asVideo = false) {
    video = asVideo;
    label.parentElement.hidden = video;
    links.querySelector(".address-label").textContent = video ? messages.youtube_address : messages.web_address;
    showPicker(false);
    warn("");
    links.hidden = false;
    const selection = editor ? editor.linkText() : body.value.slice(body.selectionStart,body.selectionEnd);
    const isUrl = /^https?:\/\/\S+$/i.test(selection);
    label.value = isUrl ? "" : selection;
    url.value = isUrl ? selection : "";
    (isUrl && !video ? label : url).focus();
  }
  function closeLink() {
    links.hidden = true;
    warn("");
    focusMessage();
  }
  links.querySelector(".cancel-link").onclick = closeLink;
  const addLink = links.querySelector(".add-link");
  links.onkeydown = event => {
    if (event.key === "Enter" && !event.isComposing && event.target instanceof HTMLInputElement) {
      event.preventDefault();
      addLink.click();
    }
  };
  addLink.onclick = () => {
    if (video) {
      let id;
      try {
        const address = new URL(url.value.trim());
        if (!["https:", "http:"].includes(address.protocol) || address.username || address.password || address.port) throw Error();
        if (address.hostname === "youtu.be") id = address.pathname.slice(1);
        if (["www.youtube.com","m.youtube.com","youtube.com"].includes(address.hostname)) {
          id = address.pathname === "/watch" ? address.searchParams.get("v") : address.pathname.match(/^\/(?:shorts|embed|live)\/([^/]+)$/)?.[1];
        }
        if (!/^[a-zA-Z0-9_-]{11}$/.test(id)) throw Error();
      } catch {
        return warn(messages.youtube_invalid);
      }
      const address = "https://www.youtube.com/watch?v=" + id;
      if (editor) editor.standaloneLine(address);
      else {
        const value = "\n" + address + "\n";
        insert(value,value.length);
      }
      closeLink();
      return;
    }
    try {
      const address = new URL(url.value.trim());
      const text = label.value.trim() || address.href;
      if (!/^https?:\/\//i.test(url.value.trim()) || /[\s\\]/.test(url.value.trim()) || address.username || address.password ||
          address.href.length > 2048 || text.length > 512 || /[\[\]]/.test(text)) throw Error();
      const bb = markup.value === "bbcode";
      const href = new URL(bb ? address.href.replaceAll("[", "%5B").replaceAll("]", "%5D") :
        address.href.replaceAll("(", "%28").replaceAll(")", "%29")).href;
      if (href.length > 2048) throw Error();
      if (editor) {
        if (!editor.link(text, href)) return;
      }
      else {
        const value = bb ? "[url=" + href + "]" + text + "[/url]" : "[" + text + "](" + href + ")";
        if (!insert(value, value.length)) return;
      }
      closeLink();
    } catch { warn(messages.address_invalid); }
  };
  function sourceMode() {
    const selection = editor?.selectedRange();
    generation++;
    warn("");
    links.hidden = true;
    editor?.destroy();
    editor = null;
    body.hidden = markup.hidden = false;
    body.required = true;
    host.hidden = true;
    for (const btn of tools.querySelectorAll("[aria-pressed]")) btn.removeAttribute("aria-pressed");
    sourceButton.setAttribute("aria-pressed", "true");
    visualButton.setAttribute("aria-pressed", "false");
    updateTools();
    if (selection?.text) {
      const candidates = [];
      let start = body.value.indexOf(selection.text);
      while (start >= 0) {
        candidates.push(start);
        start = body.value.indexOf(selection.text, start + selection.text.length);
      }
      if (candidates.length) {
        const near = body.value.length * selection.fraction;
        const first = candidates.reduce((a,b) => Math.abs(a-near) <= Math.abs(b-near) ? a : b);
        body.setSelectionRange(first, first + selection.text.length);
      }
    }
  }
  async function visualMode(focus) {
    if (editor) return focusMessage();
    warn("");
    const source = body.value;
    const mode = markup.value;
    const selection = { text: source.slice(body.selectionStart, body.selectionEnd),
      fraction: body.selectionStart / Math.max(1, source.length) };
    if (mode === "plain") return warn(messages.plain_visual);
    const id = ++generation;
    let fragment = initial.content;
    try {
      if (source.length > body.maxLength) throw Error("Use Source to shorten this message to 10,000 characters.");
      if (original !== source || dialect !== mode) {
        const rendered = await fetchFragment(source, mode);
        if (id !== generation || source !== body.value || mode !== markup.value) return;
        fragment = rendered;
      }
      host.hidden = false;
      editor = window.RubyBoardEditor(host, fragment, mode, value => {
        if (value.length > body.maxLength) {
          warn(messages.format_limit);
          return false;
        }
        warn("");
        body.value = value;
        body.dispatchEvent(new Event("input",{bubbles:true}));
        return true;
      }, openLink, warn, messages);
      showPicker(false);
      help.open = false;
      body.required = false;
      body.hidden = markup.hidden = true;
      sourceButton.setAttribute("aria-pressed","false");
      visualButton.setAttribute("aria-pressed","true");
      updateTools();
      if (focus) {
        editor.selectRange(selection);
        editor.focus();
      }
    } catch (error) {
      if (id !== generation || source !== body.value || mode !== markup.value) return;
      sourceMode();
      warn(error.message?.startsWith("Use Source") ? messages.shorten_source : messages.visual_unavailable);
    }
  }
  if (window.RubyBoardEditor) {
    mode.hidden = false;
    visualButton.onclick = () => visualMode(true);
    sourceButton.onclick = () => { sourceMode(); body.focus(); };
    form.querySelector('label[for="body"]')?.addEventListener("click", event => {
      if (editor) {event.preventDefault();editor.focus();}
    });
  }
  form.addEventListener("submit", event => {
    if (event.submitter?.formNoValidate) return;
    if (!body.value.trim() || !links.hidden) {
      event.preventDefault();
      event.stopImmediatePropagation();
      warn(!links.hidden ? messages.insert_cancel : messages.write_message);
      if (links.hidden) focusMessage();
      else url.focus();
    }
  });

  async function fetchFragment(source, mode, signal, postId) {
    const response = await fetch(form.dataset.previewUrl, {
      method:"POST", credentials:"same-origin", redirect:"error", signal,
      headers: {
        "X-CSRF-Token": document.querySelector('meta[name="csrf-token"]').content,
        "Content-Type":"application/json", Accept:"application/json"
      },
      body:JSON.stringify({body:source, markup:mode, post_id:postId})
    });
    if (!response.ok) throw Error("Preview unavailable");
    const result = await response.json();
    const fragment = document.createElement("template");
    fragment.innerHTML = result.html;
    return fragment.content;
  }

  function report(message, problem = false) {
    if (!status) return;
    status.textContent = message;
    status.classList.toggle("problem", problem);
  }

  // The Rails endpoint returns the same allowlisted fragment used by the thread.
  // Ignore responses for text that has already changed.
  async function renderPreview() {
    const controller = new AbortController();
    request = controller;
    const source = body.value;
    const mode = markup.value;
    const timeout = setTimeout(() => controller.abort(), 12000);
    try {
      const fragment = await fetchFragment(source, mode, controller.signal, form.dataset.previewPost);
      if (request !== controller) return;
      output.replaceChildren(fragment);
      previewStatus.textContent = "";
    } catch {
      if (request !== controller) return;
      output.textContent = source;
      previewStatus.textContent = messages.preview_unavailable;
    } finally {
      clearTimeout(timeout);
      if (request === controller) request = null;
    }
  }

  function cancelPreview() {
    request?.abort();
    request = null;
    clearTimeout(nextPreview);
  }

  function schedulePreview(delay) {
    cancelPreview();
    if (preview.hidden) return;
    preview.querySelector(".preview-title").textContent = subject?.value.trim() || "";
    previewStatus.textContent = messages.updating;
    nextPreview = setTimeout(renderPreview, delay);
  }

  setPreviewButton();
  previewButton.addEventListener("click", event => {
    event.preventDefault();
    preview.hidden = !preview.hidden;
    setPreviewButton();
    schedulePreview(0);
    if (!preview.hidden) preview.scrollIntoView({ block: "nearest" });
  });

  function showPicker(visible) {
    picker.hidden = !visible;
    if (visible) {
      links.hidden = true;
      filter.value = "";
      filterFaces();
      picker.querySelector(".smiley-grid").scrollTop = 0;
    }
    smileButton.setAttribute("aria-expanded", String(visible));
  }

  function updateTools() {
    tools.hidden = markup.value === "plain";
    const bb = markup.value === "bbcode";
    for (const button of tools.querySelectorAll("[data-tool]")) {
      const tool = button.dataset.tool;
      button.hidden = (["undo","redo","clear"].includes(tool) && !editor) ||
        (tool === "heading" && bb) || (tool === "underline" && !bb);
    }
    showPicker(false);
    help.open = false;
  }

  function insert(value, from, to = from) {
    const start = body.selectionStart;
    const end = body.selectionEnd;
    if (body.value.length + value.length - (end - start) > body.maxLength) {
      warn(messages.shorten_for_format);
      return false;
    }
    body.focus();
    body.setRangeText(value, start, end, "end");
    body.setSelectionRange(start + from, start + to);
    body.dispatchEvent(new Event("input", { bubbles: true }));
    return true;
  }

  function format(action) {
    const bb = markup.value === "bbcode";
    const selection = body.value.slice(body.selectionStart, body.selectionEnd);
    const lineStart = body.selectionStart && body.value[body.selectionStart-1] !== "\n" ? "\n" : "";
    const lineEnd = body.value[body.selectionEnd] === "\n" ? "" : "\n";
    if (action === "link") return openLink();
    if (action === "heading") {
      return insert(lineStart + "# " + selection + lineEnd, lineStart.length + 2, lineStart.length + 2 + selection.length);
    }
    if (action === "numbers") {
      const items = selection.split("\n").map((line,i) => (bb ? "[*]" : (i+1) + ". ") + line);
      const value = lineStart + (bb ? "[list=1]" : "") + items.join("\n") + (bb ? "[/list]" : "") + lineEnd;
      const start = lineStart.length + (bb ? 11 : 3);
      return insert(value,start,start + items[0].length - 3);
    }
    if (action === "list") {
      const items = selection.split("\n").map(line => (bb ? "[*]" : "- ") + line);
      const value = lineStart + (bb ? "[list]\n" : "") + items.join("\n") + (bb ? "\n[/list]" : "") + lineEnd;
      const start = lineStart.length + (bb ? 10 : 2);
      return insert(value, start, start + items[0].length - (bb ? 3 : 2));
    }
    if (action === "quote" && !bb) {
      const lines = selection.split("\n").map(line => "> " + line).join("\n");
      return insert(lineStart + lines + lineEnd, lineStart.length + 2, lineStart.length + lines.length);
    }
    const names = { underline:"u", bold:"b", italic:"i", strike:"s", spoiler:"spoiler", quote:"quote", code:"code" };
    const markers = { bold:"**", italic:"*", strike:"~~", spoiler:"||", code:"`" };
    const selected = selection;
    let left = bb ? "[" + names[action] + "]" : markers[action];
    let right = bb ? "[/" + names[action] + "]" : markers[action];
    if (!bb && action === "code" && (selected.includes("\n") || selected.includes("`"))) {
      left = lineStart + "```\n";
      right = "\n```" + lineEnd;
    }
    if (!bb && action !== "code" && selected.includes("\n")) {
      const lines = selected.split("\n").map(line => line.replace(/^(\s*)(\S.*)$/, "$1" + left + "$2" + right));
      const formatted = lines.join("\n");
      return insert(formatted, 0, formatted.length);
    }
    insert(left + selected + right, left.length, left.length + selected.length);
  }

  updateTools();
  markup.addEventListener("change", () => { warn(""); updateTools(); changed(); });
  tools.addEventListener("click", event => {
    const tool = event.target.closest("button")?.dataset.tool;
    if (!tool) return;
    help.open = false;
    if (tool === "youtube") return openLink(true);
    if (tool === "smile") {
      showPicker(picker.hidden);
      if (!picker.hidden && event.detail === 0) filter.focus();
      return;
    }
    showPicker(false);
    if (editor) editor.format(tool); else format(tool);
  });
  picker.addEventListener("click", event => {
    const token = event.target.closest("button")?.dataset.smiley;
    if (!token) return;
    if (editor) {
      editor.smile(event.target.closest("button"));
      showPicker(false);
      return;
    }
    const prefix = /\S$/.test(body.value.slice(0, body.selectionStart)) ? " " : "";
    const value = prefix + token + " ";
    insert(value, value.length);
    showPicker(false);
  });
  form.addEventListener("keydown", event => {
    if (event.key === "Escape") {
      if (!links.hidden) closeLink();
      if (!picker.hidden) focusMessage();
      showPicker(false);
      help.open = false;
    }
    if (event.target !== body || tools.hidden || !(event.metaKey || event.ctrlKey) || event.altKey) return;
    const action = { b:"bold", i:"italic", k:"link" }[event.key.toLowerCase()];
    if (action) {
      event.preventDefault();
      format(action);
    }
  });
  document.addEventListener("click", event => {
    if (!help.contains(event.target)) help.open = false;
  });
  body.addEventListener("input", changed);
  form.querySelectorAll("[data-inline-photo]").forEach(button => {
    button.hidden = false;
    button.addEventListener("click", () => {
      const marker = button.dataset.inlinePhoto;
      if (editor) editor.standaloneLine(marker);
      else {
        const prefix = body.selectionStart && body.value[body.selectionStart-1] !== "\n" ? "\n" : "";
        const suffix = body.value[body.selectionEnd] === "\n" ? "" : "\n";
        const value = prefix + marker + suffix;
        insert(value, value.length);
      }
    });
  });
  subject?.addEventListener("input", changed);
  window.addEventListener("online", () => schedulePreview(0));
  form.querySelector(".poll-fields")?.addEventListener("input", changed);
  if (window.RubyBoardEditor && dialect !== "plain") visualMode(false);
  if (!version) return; // Editing a published post never changes the reply draft.

  // The selected file stays in this tab until the publication request.
  const photo = form.querySelector(".compose-photo");
  const file = photo?.querySelector("input[type=file]");
  const description = photo?.querySelector("input[name=alt_text]");
  const photoSelected = () => file?.files.length || description?.value.trim();
  if (photo) {
    const clear = photo.querySelector("button");
    const figure = preview.querySelector(".preview-photo");
    const caption = figure.querySelector("figcaption");
    const canvas = figure.querySelector("canvas");
    function checkPhoto() {
      const current = file.files[0];
      clear.hidden = !photoSelected();
      file.required = description.required = !clear.hidden;
      file.setCustomValidity(current?.size > 5242880 ? messages.photo_size : "");
      description.setCustomValidity(current && !description.value.trim() ? messages.photo_description : "");
      figure.hidden = !current || !file.validity.valid;
      caption.textContent = description.value.trim() || current?.name || "";
      if (!current && status.textContent === messages.saved_photo) report(messages.saved);
    }
    photo.addEventListener("invalid", () => { photo.open = true; }, true);
    description.addEventListener("input", checkPhoto);
    checkPhoto();
    clear.addEventListener("click", () => {
      file.value = description.value = "";
      canvas.hidden = true;
      checkPhoto();
      file.focus();
    });
    file.addEventListener("change", async () => {
      canvas.hidden = true;
      checkPhoto();
      const current = file.files[0];
      if (!current || !file.validity.valid || figure.dataset.thumbnail !== "true" || !window.createImageBitmap ||
          !["image/jpeg", "image/png"].includes(current.type)) return;
      try {
        const bitmap = await createImageBitmap(current);
        if (file.files[0] === current) {
          const scale = Math.min(1, 320 / bitmap.width, 180 / bitmap.height);
          canvas.width = Math.max(1, Math.round(bitmap.width * scale));
          canvas.height = Math.max(1, Math.round(bitmap.height * scale));
          canvas.getContext("2d").drawImage(bitmap, 0, 0, canvas.width, canvas.height);
          canvas.hidden = false;
        }
        bitmap.close();
      } catch {
        // A missing thumbnail needn't block the server's own image checks.
      }
    });
    form.addEventListener("paste", event => {
      if (event.target !== body && !host.contains(event.target)) return;
      const pasted = [...(event.clipboardData?.files || [])].find(item => ["image/jpeg", "image/png"].includes(item.type));
      if (!pasted || event.clipboardData.getData("text/plain").trim()) return;
      event.preventDefault();
      event.stopPropagation();
      if (file.files.length) return warn(messages.clear_photo_first);
      try {
        const transfer = new DataTransfer();
        transfer.items.add(pasted);
        file.files = transfer.files;
        photo.open = true;
        file.dispatchEvent(new Event("change"));
        description.focus();
      } catch {
        warn(messages.choose_photo);
      }
    }, true);
  }

  function changed() {
    schedulePreview(250);
    if (!version) return;
    draft.dirty = true;
    if (draft.conflicted || draft.submitting) return;
    report(messages.unsaved);
    if (!draft.saving) scheduleSave(850);
  }

  function cancelSaveTimer() {
    clearTimeout(draft.timer);
    draft.timer = null;
  }

  function scheduleSave(delay) {
    cancelSaveTimer();
    draft.timer = setTimeout(save, delay);
  }

  function save() {
    if (!draft.dirty || draft.conflicted || draft.submitting || draft.saving) return;
    cancelSaveTimer();
    draft.dirty = false;
    const data = new FormData(form);
    data.delete("image");
    data.delete("alt_text");
    data.set("intent", "save");
    report(messages.saving);
    draft.saving = sendDraft(data);
  }

  async function sendDraft(data) {
    let saved = false;
    const controller = new AbortController();
    const timeout = setTimeout(() => controller.abort(), 15000);
    try {
      const response = await fetch(form.action, {
        method: "POST", body: data, headers: { Accept: "application/json" },
        credentials: "same-origin", redirect: "error", keepalive: true, signal: controller.signal
      });
      const result = await response.json();
      if (!response.ok) {
        draft.conflicted = response.status === 409;
        draft.dirty = true;
        report(result.error || messages.draft_not_saved, true);
        return false;
      }
      version.value = result.version;
      saved = true;
      const savedMessage = result.version ? (file?.files.length ? messages.saved_photo : messages.saved) : messages.cleared;
      report(draft.dirty ? messages.unsaved : savedMessage);
      return true;
    } catch {
      draft.dirty = true;
      report(messages.draft_connection, true);
      return false;
    } finally {
      clearTimeout(timeout);
      draft.saving = null;
      // Wait for the returned version before saving edits made during the request.
      if (saved && draft.dirty && !draft.submitting) scheduleSave(400);
    }
  }

  window.addEventListener("online", save);
  document.addEventListener("visibilitychange", () => { if (document.hidden) save(); });
  window.addEventListener("beforeunload", event => {
    if ((draft.dirty || draft.saving || photoSelected()) && !draft.submitting) {
      event.preventDefault();
      event.returnValue = true;
    }
  });
  window.addEventListener("pageshow", event => {
    if (event.persisted) {
      draft.submitting = false;
      schedulePreview(0);
    }
  });

  form.addEventListener("submit", async event => {
    if (draft.submitting || draft.conflicted) {
      event.preventDefault();
      return;
    }
    cancelSaveTimer();
    if (event.submitter === saveButton) {
      event.preventDefault();
      if (draft.saving) {
        await draft.saving;
        if (!draft.dirty) return;
      }
      draft.dirty = true;
      save();
      return;
    }
    draft.submitting = true;
    if (!draft.saving) {
      cancelPreview();
      return;
    }
    event.preventDefault();
    const button = event.submitter;
    report(messages.finishing);
    const saved = await draft.saving;
    draft.submitting = false;
    if (saved) form.requestSubmit(button || undefined);
  });

  // Direct replies keep the text (and any selected photo) in this tab.
  // Normal links still open a preselected reply without JavaScript.
  const target = form.querySelector(".reply-target");
  if (target) {
    for (const link of document.querySelectorAll(".reply-post")) {
      link.addEventListener("click", event => {
        if (event.ctrlKey || event.metaKey || event.shiftKey || event.altKey) return;
        event.preventDefault();
        const field = target.querySelector("input");
        field.value = link.dataset.parentId;
        field.disabled = false;
        field.checked = true;
        target.querySelector("span").textContent = link.dataset.parentLabel;
        target.hidden = false;
        focusMessage();
        form.scrollIntoView({ block: "nearest" });
      });
    }
  }

  const tray = document.querySelector(".quote-tray");
  if (!tray) return;
  const add = document.getElementById("add-quotes");
  const boxes = Array.from(document.querySelectorAll(".multi-quote input"));
  const selected = () => boxes.filter(box => box.checked);
  function refresh() {
    const count = selected().length;
    tray.hidden = !count;
    add.textContent = messages.quote_selected.replace("%{count}", count);
  }
  function clearSelection() {
    boxes.forEach(box => box.checked = false);
    refresh();
  }
  function insertQuotes(elements) {
    const quotations = elements.map(element =>
      element.closest(".post-actions").querySelector("template").content.textContent
    );
    if (editor) {
      if (editor.quote(quotations)) clearSelection();
      form.scrollIntoView({block:"nearest"});
      return;
    }
    const separator = !body.value || body.value.endsWith("\n\n") ? "" : body.value.endsWith("\n") ? "\n" : "\n\n";
    const next = body.value + separator + quotations.join("");
    if (next.length > body.maxLength) {
      report(messages.quote_limit, true);
    } else {
      body.value = next;
      body.setSelectionRange(next.length, next.length);
      changed();
      clearSelection();
    }
    form.scrollIntoView({ block: "nearest" });
    body.focus({ preventScroll: true });
    body.scrollTop = body.scrollHeight;
  }
  boxes.forEach(box => {
    box.parentElement.hidden = false;
    box.addEventListener("change", refresh);
  });
  add.addEventListener("click", () => insertQuotes(selected()));
  document.getElementById("clear-quotes").addEventListener("click", clearSelection);
  for (const link of document.querySelectorAll(".quote-post")) {
    link.addEventListener("click", event => {
      if (event.ctrlKey || event.metaKey || event.shiftKey || event.altKey) return;
      event.preventDefault();
      insertQuotes([link]);
    });
  }
})();
