// The copy and preview actions read the last saved package. Keep the
// owner's work in this tab, including any files still on their computer.
for (const form of document.querySelectorAll(".package-editor")) {
  const panel = form.closest(".panel")
  const copy = panel.querySelector(".package-copy")
  const preview = panel.querySelector("[data-tab-label]")
  const savedLabel = preview?.textContent
  const reminder = form.querySelector(".package-pending")
  const controls = Array.from(form.querySelectorAll("input[name], textarea[name], select[name]"))

  function changed(field) {
    switch (field.type) {
      case "hidden": case "submit": return false
      case "file": return field.files.length > 0
      case "checkbox": case "radio": return field.checked !== field.defaultChecked
      case "select-one": {
        const original = Array.from(field.options).findIndex(option => option.defaultSelected)
        return field.selectedIndex !== Math.max(0, original)
      }
      default: return field.value !== field.defaultValue
    }
  }

  function warn(event) {
    event.preventDefault()
    event.returnValue = true
  }

  function update() {
    const pending = form.dataset.rejected === "true" || controls.some(changed)
    reminder.hidden = !pending
    if (copy) {
      copy.querySelector("button").hidden = pending
      copy.querySelector("span").hidden = !pending
    }
    if (preview) {
      preview.target = pending ? "_blank" : "_self"
      preview.rel = "noopener"
      preview.textContent = pending ? preview.dataset.tabLabel : savedLabel
    }
    if (pending) window.addEventListener("beforeunload", warn)
    else window.removeEventListener("beforeunload", warn)
  }

  form.addEventListener("input", update)
  form.addEventListener("change", update)
  form.addEventListener("submit", () => window.removeEventListener("beforeunload", warn))
  window.addEventListener("pageshow", update)
  update()
}
