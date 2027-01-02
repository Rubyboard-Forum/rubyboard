// The text box is the form value. The buttons edit that same source, and
// every preview goes through the board's normal template parser.
for (const studio of document.querySelectorAll("[data-template-editor]")) {
  const form = studio.querySelector("#template-save")
  const source = form.querySelector("#template-source")
  const required = JSON.parse(form.dataset.required)
  const optional = JSON.parse(form.dataset.optional)
  const labels = JSON.parse(form.dataset.names)
  const rows = form.querySelector(".template-blocks")
  const chooser = form.querySelector(".template-add select")
  const add = form.querySelector(".template-add button")
  const heading = form.querySelector(".template-heading-field input")
  const arrange = form.querySelector(".template-arrange")
  const raw = form.querySelector(".template-source")
  const toggle = form.querySelector("[data-toggle-source]")
  const codeLabel = toggle.textContent
  const diff = studio.querySelector(".template-diff tbody")
  const before = diff.dataset.base.split("\n")
  const undo = form.querySelector("[data-undo]")
  const proof = studio.querySelector("#template-proof")
  const copy = studio.querySelector("#template-copy")
  const devices = studio.querySelector(".template-size [role=group]")
  const workbench = studio.querySelector(".template-workbench")
  const preview = studio.querySelector(".template-preview")
  const topic = proof.querySelector("select")
  const frame = preview.querySelector("iframe")
  let previousTopic = topic?.value
  let previewScroll = 0
  let timer

  function parse({ syncHeading = false } = {}) {
    const blocks = []
    for (const line of source.value.split("\n").map(line => line.trim()).filter(Boolean)) {
      const match = /^\[([a-z]+)\](?: (.+))?$/.exec(line)
      if (!match) return null
      const [, name, text] = match
      if (!(required.includes(name) || optional.includes(name)) || blocks.includes(name)) return null
      if (name === "heading") {
        if (!text || [...text].length > 70 || /[<>\[\]]/.test(text)) return null
        if (syncHeading) heading.value = text
      } else if (text) return null
      blocks.push(name)
    }
    if (!required.every(name => blocks.includes(name))) return null
    if (blocks.indexOf("forums") > blocks.indexOf("sidebar")) return null
    return blocks
  }

  function buttonDisabled(blocks, name, direction) {
    const index = blocks.indexOf(name)
    if (direction === "up") return index === 0 || (name === "sidebar" && blocks[index - 1] === "forums")
    if (direction === "down") return index === blocks.length - 1 || (name === "forums" && blocks[index + 1] === "sidebar")
    return false
  }

  function showBlocks(blocks) {
    rows.replaceChildren()
    const template = form.querySelector("#template-block")
    for (const name of blocks) {
      const li = template.content.firstElementChild.cloneNode(true)
      li.dataset.block = name
      li.querySelector(".template-block-label").textContent = labels[name]
      for (const button of li.querySelectorAll("button")) {
        const direction = button.dataset.shift
        button.hidden = direction === "hide" && !optional.includes(name)
        button.disabled = buttonDisabled(blocks, name, direction)
        button.title = button.dataset.label.replace("@", labels[name])
        button.setAttribute("aria-label", button.title)
      }
      rows.append(li)
    }
    chooser.length = 1
    for (const name of optional) {
      if (!blocks.includes(name)) chooser.add(new Option(labels[name], name))
    }
    chooser.parentElement.hidden = chooser.length === 1
    add.disabled = true
    heading.parentElement.hidden = !blocks.includes("heading")
  }

  function showSource(show) {
    const blocks = show ? null : parse({ syncHeading: true })
    if (blocks) showBlocks(blocks)
    raw.hidden = !!blocks
    arrange.hidden = !blocks
    toggle.textContent = blocks ? codeLabel : toggle.dataset.arrange
    form.querySelector(".template-invalid").textContent = !show && !blocks ? form.dataset.invalid : ""
  }

  function compare() {
    const lines = source.value.split("\n")
    diff.replaceChildren()
    for (let index = 0; index < Math.max(before.length, lines.length); index++) {
      const row = diff.insertRow()
      const left = before[index] || ""
      const right = lines[index] || ""
      row.dataset.different = left !== right
      row.insertCell().textContent = left
      row.insertCell().textContent = right
    }
  }

  function warn(event) {
    event.preventDefault()
    event.returnValue = true
  }

  function changed(refresh = true) {
    const dirty = source.value !== form.dataset.saved
    undo.hidden = form.querySelector(".template-save small").hidden = !dirty
    if (dirty) window.addEventListener("beforeunload", warn)
    else window.removeEventListener("beforeunload", warn)
    compare()
    clearTimeout(timer)
    if (refresh) timer = setTimeout(() => {
      const valid = parse()
      form.querySelector(".template-invalid").textContent = valid ? "" : form.dataset.invalid
      if (valid) proof.requestSubmit()
    }, 350)
  }

  function update(blocks) {
    source.value = blocks.map(name => name === "heading" ? "[heading] " + heading.value : "[" + name + "]").join("\n")
    showBlocks(blocks)
    changed()
  }

  function currentBlocks() {
    return Array.from(rows.children, row => row.dataset.block)
  }

  rows.addEventListener("click", event => {
    const button = event.target.closest("button")
    if (!button) return
    const name = button.closest("li").dataset.block
    const blocks = currentBlocks()
    const index = blocks.indexOf(name)
    const direction = button.dataset.shift
    if (buttonDisabled(blocks, name, direction)) return
    blocks.splice(index, 1)
    if (direction !== "hide") blocks.splice(index + (direction === "up" ? -1 : 1), 0, name)
    update(blocks)
    const row = rows.children[direction === "hide" ? Math.min(index, blocks.length - 1) : blocks.indexOf(name)]
    const focus = row.querySelector('[data-shift="' + direction + '"]:not(:disabled):not([hidden])')
    const target = focus || row.querySelector("button:not(:disabled):not([hidden])")
    target?.focus()
  })

  chooser.addEventListener("change", () => { add.disabled = !chooser.value })
  add.addEventListener("click", () => {
    const value = chooser.value
    if (!value) return
    if (value === "heading") heading.value = form.dataset.newHeading
    const blocks = currentBlocks()
    if (value === "heading" || value === "recent") blocks.splice(blocks.indexOf("forums"), 0, value)
    else blocks.push(value)
    update(blocks)
    if (value === "heading") heading.select()
    else rows.children[blocks.indexOf(value)].querySelector("[data-shift=hide]").focus()
  })
  heading.addEventListener("input", () => update(currentBlocks()))
  toggle.addEventListener("click", () => {
    showSource(raw.hidden)
    if (!raw.hidden) source.focus()
  })
  source.addEventListener("input", () => changed())
  undo.addEventListener("click", () => {
    source.value = form.dataset.saved
    showSource(!raw.hidden)
    changed()
  })
  devices.addEventListener("click", event => {
    const button = event.target.closest("[data-device]")
    if (!button) return
    workbench.dataset.screen = button.dataset.device
    for (const other of devices.querySelectorAll("button")) {
      other.setAttribute("aria-pressed", other === button)
    }
    preview.scrollIntoView({ block: "nearest" })
  })

  proof.addEventListener("submit", () => {
    clearTimeout(timer)
    copy.value = source.value
    // Keep a signature or sidebar in sight while its blocks move.
    previewScroll = previousTopic === topic?.value && frame.contentDocument ? frame.contentWindow.scrollY : 0
    previousTopic = topic?.value
  })
  frame.addEventListener("load", () => {
    if (previewScroll) requestAnimationFrame(() => {
      if (frame.contentDocument) frame.contentWindow.scrollTo(0, previewScroll)
    })
  })
  topic?.addEventListener("change", () => proof.requestSubmit())
  form.addEventListener("submit", () => {
    clearTimeout(timer)
    window.removeEventListener("beforeunload", warn)
  })
  studio.querySelector('a[href="#templates-compare"]')?.addEventListener("click", () => {
    studio.querySelector("#templates-compare").open = true
  })
  toggle.hidden = devices.hidden = proof.hidden = false
  showSource(false)
  changed(source.value !== form.dataset.saved)
}
