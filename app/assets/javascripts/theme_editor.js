// Hex fields work on their own. Keep the optional native picker in step
// without replacing a partial or invalid value the owner is still typing.
for (const pair of document.querySelectorAll(".theme-colour")) {
  const hex = pair.querySelector('input[type="text"]')
  const colour = pair.querySelector('input[type="color"]')
  if (colour.type !== "color") continue

  function updatePicker() {
    if (/^#[0-9a-f]{6}$/i.test(hex.value)) colour.value = hex.value
  }
  colour.addEventListener("input", () => { hex.value = colour.value })
  hex.addEventListener("input", updatePicker)
  window.addEventListener("pageshow", updatePicker)
  updatePicker()
  colour.hidden = false
}

// Use the same palette rules as ThemePalette before the browser submits
// the form. A rejected colour would otherwise cost the owner every file.
function themeLuminance(colour) {
  const [red, green, blue] = colour.slice(1).match(/../g).map(hex => {
    const channel = parseInt(hex, 16) / 255
    return channel <= 0.04045 ? channel / 12.92 : ((channel + 0.055) / 1.055) ** 2.4
  })
  return 0.2126 * red + 0.7152 * green + 0.0722 * blue
}

function contrastChecker(form, field, drawing) {
  const well = form.querySelector(".colour-well")
  const rules = JSON.parse(well.dataset.contrast)
  const help = JSON.parse(well.dataset.help)
  const notes = form.querySelector(".contrast-notes")
  const controls = Array.from(well.querySelectorAll('input[type="text"]'))

  return function check() {
    const problems = []
    function compare(key, ink, background, target = key) {
      const first = themeLuminance(ink) + 0.05
      const second = themeLuminance(background) + 0.05
      if (Math.max(first, second) / Math.min(first, second) >= rules.minimum) return
      problems.push(help[key])
      field(target).setCustomValidity(help[key])
    }

    for (const control of controls) control.setCustomValidity("")
    if (controls.every(control => /^#[0-9a-f]{6}$/i.test(control.value))) {
      for (const key of ["accent", "highlight"]) compare(key, "#ffffff", field(key).value)
      const ink = themeLuminance(field("surface").value) < rules.threshold ? rules.light : rules.dark
      for (const key of ["surface", "stripe"]) {
        compare(key, ink, field(key).value)
        compare("link_" + key, field("link").value, field(key).value, "link")
      }
      const shade = rules.banners[field("banner").value]
      const background = field(shade)?.value || shade
      drawing.style.setProperty("--swatch-title-background", background)
      compare("lettering", field("lettering").value, background)
    }
    const message = problems.join(" ")
    if (notes.textContent !== message) notes.textContent = message
  }
}

// The small drawing is a guide. The full preview uses the normal board
// templates, the saved artwork and this board's own forums and posts.
for (const sample of document.querySelectorAll(".studio-example")) {
  const form = sample.closest("form")
  const choices = sample.querySelector(".studio-choices")
  const drawing = sample.querySelector(".studio-drawing")
  const select = choices.querySelector("select")
  const entries = JSON.parse(drawing.dataset.entries)
  const looks = JSON.parse(choices.dataset.looks)
  const saved = JSON.parse(choices.dataset.saved)
  const parts = Array.from(form.querySelectorAll("[data-part]"))
  const field = key => form.elements.namedItem("extension_settings[" + key + "]")
  const validateContrast = contrastChecker(form, field, drawing)
  const colours = ["page", "link", "surface", "stripe", "highlight", "accent", "lettering"]

  const pages = Array.from(sample.querySelectorAll("[data-sample-page]"))

  function showPage(page) {
    drawing.dataset.page = page
    for (const button of pages) {
      button.setAttribute("aria-pressed", String(button.dataset.samplePage === page))
    }
  }

  for (const button of pages) {
    button.addEventListener("click", () => showPage(button.dataset.samplePage))
  }

  function draw() {
    for (const part of parts) drawing.dataset[part.dataset.part] = part.value
    if (drawing.dataset.entry === "auto") drawing.dataset.entry = entries[drawing.dataset.icons] || "classic"
    drawing.dataset.banner = field("banner").value
    drawing.dataset.mark = field("mark").value
    sample.dataset.icons = drawing.dataset.icons
    validateContrast()
    for (const key of colours) {
      const value = field(key).value
      if (/^#[0-9a-f]{6}$/i.test(value)) drawing.style.setProperty("--swatch-" + key, value)
    }
  }

  select.addEventListener("change", () => {
    const look = select.value === "saved" ? saved : looks[select.value]
    if (!look) return
    for (const part of parts) {
      part.value = look.design?.[part.dataset.part] || part.options[0].value
    }
    for (const key of [...colours, "layout", "font", "mark", "banner"]) {
      const control = field(key)
      control.value = look[key]
      control.dispatchEvent(new Event("input"))
    }
    showPage("home")
    draw()
  })
  form.addEventListener("input", event => {
    if (event.target === select || event.target.type === "file" || event.target === field("name")) return
    const views = { topics: "forum", authors: "topic", entry: "topic", sidebar: "home", index: "home", categories: "home" }
    const page = views[event.target.dataset.part]
    if (page) showPage(page)
    select.value = ""
    draw()
  })
  window.addEventListener("pageshow", draw)
  draw()
  sample.hidden = false
}
