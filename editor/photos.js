// File uploads share the text draft's version. Only one request may
// change either at a time, even when several pictures are pasted.
window.RubyBoardPhotos = function({form, body, host, getEditor, messages, changed, save, insert, warn}) {
  const panel = form.querySelector(".composer-photos");
  const file = panel?.querySelector("input[type=file]");
  const feedback = panel?.querySelector(".photo-feedback");
  const rows = () => [...form.querySelectorAll(".compose-image")];
  const pending = new Map();
  const rejected = new Map();
  const marker = row => "{{photo:" + row.dataset.photoId + "}}";
  const caption = row => row.querySelector(".photo-description");
  const checkbox = row => row.querySelector(".photo-delete input");
  const active = row => !checkbox(row)?.checked;
  const attached = () => rows().filter(row => row.dataset.photoId && active(row));

  // Never resolve a URL from a marker typed into the body or pasted HTML.
  function lookup(token) {
    if (!/^\{\{photo:[1-9]\d{0,18}\}\}$/.test(token)) return null;
    const row = attached().find(item => marker(item) === token);
    if (!row) return null;
    const description = caption(row)?.value ?? row.querySelector(".published-description").textContent;
    return {
      src: (panel || row).dataset.showImages === "true" ? row.dataset.photoUrl : null,
      alt: description.trim() || messages.photo_alt
    };
  }

  function sync() {
    const visual = !!getEditor();
    const lines = body.value.split("\n");
    for (const row of rows()) {
      const ready = row.dataset.photoId && active(row);
      const placed = ready && lines.includes(marker(row));
      row.querySelector(".photo-token").hidden = !ready || visual;
      row.querySelector(".photo-placement").hidden = !ready;
      for (const button of row.querySelectorAll("[data-move]")) button.hidden = !visual || !placed;
      const field = caption(row);
      if (field) {
        field.required = !!ready;
        field.setCustomValidity(ready && !field.value.trim() ? messages.photo_description : "");
      }
    }
    if (file) {
      file.closest(".compose-photo").hidden = rows().filter(active).length >= Number(panel.dataset.limit);
    }
    if (panel) panel.querySelector(".photo-expiry").hidden = !attached().length;
  }

  function place(row, action) {
    const token = marker(row);
    const editor = getEditor();
    if (editor) {
      if (!editor.placePhoto(token, action) && action !== "unplace") warn(messages.photo_unplaced);
    } else if (action === "insert") {
      // A file picked with a sentence selected must not replace the sentence.
      body.setSelectionRange(body.selectionEnd, body.selectionEnd);
      const prefix = body.selectionStart && body.value[body.selectionStart-1] !== "\n" ? "\n" : "";
      const value = prefix + token + "\n";
      insert(value, value.length);
    }
    sync();
  }

  function bind(row) {
    for (const button of row.querySelectorAll(".photo-placement button")) {
      button.addEventListener("click", () => place(row, button.dataset.move || "insert"));
    }
    const field = caption(row);
    if (!field) return; // An edit of a published post only changes placement.
    const remove = checkbox(row);
    const button = document.createElement("button");
    button.type = "button";
    button.className = "text-action discard-image";
    button.title = remove.parentElement.textContent.trim();
    button.textContent = messages.discard_photo;
    button.addEventListener("click", () => remove.click());
    remove.parentElement.hidden = true;
    remove.parentElement.after(button);
    field.addEventListener("input", () => {
      if (row.dataset.photoId) {
        const thumbnail = row.querySelector("img");
        if (thumbnail) thumbnail.alt = field.value;
        getEditor()?.refreshPhoto(marker(row));
      }
      changed();
    });
    remove.addEventListener("change", () => {
      if (!remove.checked || !window.confirm(messages.remove_photo)) {
        remove.checked = false;
        return;
      }
      if (pending.delete(row) || rejected.delete(row)) {
        row.remove();
      } else {
        place(row, "unplace");
        row.hidden = true;
        // The server strips just the parsed placements from Source. Code
        // samples containing the same token are deliberately left alone.
      }
      feedback.textContent = "";
      sync();
      changed();
      save();
    });
  }

  function enqueue(files) {
    feedback.textContent = "";
    if (!files.length) return;
    if (rows().filter(active).length + files.length > Number(panel.dataset.limit)) {
      feedback.textContent = messages.photo_limit;
      return;
    }
    for (const item of files) {
      if (!["image/jpeg","image/png"].includes(item.type) || !item.size || item.size > 5242880) {
        feedback.textContent = item.size > 5242880 ? messages.photo_size : messages.photo_type;
        return;
      }
    }

    let first;
    for (const item of files) {
      const row = panel.querySelector(".empty-photo").content.firstElementChild.cloneNode(true);
      row.classList.add("uploading");
      const name = document.createElement("small");
      name.textContent = item.name;
      row.prepend(name);
      const field = caption(row);
      first ||= field;
      field.removeAttribute("name");
      checkbox(row).removeAttribute("name");
      pending.set(row, item);
      bind(row);
      panel.querySelector(".photo-list").append(row);
    }
    sync();
    changed();
    save();
    first.focus();
  }

  function next(data) {
    const [row, item] = pending.entries().next().value || [];
    if (!row) return;
    row.querySelector(".discard-image").disabled = true;
    checkbox(row).disabled = true;
    data.set("image", item);
    data.set("alt_text", caption(row).value);
    feedback.textContent = messages.uploading;
    return row;
  }

  function saved(data, row, photo) {
    const removed = data.getAll("remove_photos[]");
    for (const item of rows()) if (removed.includes(item.dataset.photoId)) item.remove();
    if (row) {
      if (!photo?.id || !photo.url) throw Error(messages.upload_failed);
      row.dataset.photoId = photo.id;
      row.dataset.photoUrl = photo.url;
      caption(row).name = "photo_descriptions[" + photo.id + "]";
      const remove = checkbox(row);
      remove.name = "remove_photos[]";
      remove.value = photo.id;
      remove.disabled = false;
      row.querySelector(".discard-image").disabled = false;
      pending.delete(row);
      row.querySelector("small").remove();
      row.classList.remove("uploading");
      row.querySelector(".photo-token").textContent = marker(row);
      row.querySelector("[data-inline-photo]").dataset.inlinePhoto = marker(row);
      const {src, alt} = lookup(marker(row));
      if (src) {
        const image = new Image();
        image.className = "compose-thumbnail";
        image.src = src;
        image.alt = alt;
        row.prepend(image);
      }
      feedback.textContent = pending.size ? messages.uploading : "";
      const focused = document.activeElement;
      place(row, "insert");
      if (focused?.matches(".photo-description")) focused.focus();
      // The next save records the placement and any caption typed in flight.
      changed();
    }
    sync();
  }

  function failed(row, message, rejectedFile = false) {
    if (!row) return;
    checkbox(row).disabled = false;
    const discard = row.querySelector(".discard-image");
    discard.disabled = false;
    if (!rejectedFile) {
      feedback.textContent = message || messages.upload_failed;
      return;
    }

    // Keep an invalid file out of automatic retries. Text, other photos
    // and captions can still be saved while the writer chooses what to do.
    rejected.set(row, pending.get(row));
    pending.delete(row);
    feedback.textContent = "";
    row.classList.remove("uploading");
    const error = document.createElement("small");
    error.className = "upload-error";
    error.setAttribute("role", "alert");
    error.textContent = message || messages.upload_failed;
    const retry = document.createElement("button");
    retry.className = "text-action retry-image";
    retry.type = "button";
    retry.textContent = messages.retry_photo;
    retry.onclick = () => {
      pending.set(row, rejected.get(row));
      rejected.delete(row);
      error.remove();
      retry.remove();
      row.classList.add("uploading");
      changed();
      save();
    };
    discard.before(error, retry);
  }

  function preview() {
    const photos = attached();
    if (!panel || !photos.length) return {};
    return {
      submission_key: form.elements.submission_key.value,
      draft_version: form.elements.draft_version.value,
      photo_descriptions: Object.fromEntries(photos.map(row => [row.dataset.photoId, caption(row).value])),
      remove_photos: rows().filter(row => !active(row)).map(row => row.dataset.photoId)
    };
  }

  if (file) {
    file.multiple = true;
    panel.querySelector(".photo-fallback").remove();
    file.addEventListener("change", () => {
      const selected = [...file.files];
      file.value = "";
      enqueue(selected);
    });
    for (const type of ["paste", "drop"]) {
      form.addEventListener(type, event => {
        if (event.target !== body && !host.contains(event.target)) return;
        const transfer = event.clipboardData || event.dataTransfer;
        if (!transfer?.files.length || (type === "paste" && transfer.getData("text/plain").trim())) return;
        event.preventDefault();
        event.stopPropagation();
        enqueue([...transfer.files]);
      }, true);
    }
    form.addEventListener("dragover", event => {
      if (event.dataTransfer?.types.includes("Files")) event.preventDefault();
    });
  }
  rows().forEach(bind);
  sync();
  return {sync, lookup, preview, next, saved, failed,
    pending: () => pending.size > 0, rejected: () => rejected.size > 0};
};
