// A canvas keeps a local selection out of the network and the page's
// URLs. Only the server may accept a file and publish its processed copy.
function drawArtwork(canvas, picture, edge) {
  canvas.hidden = !picture
  if (!picture) {
    canvas.width = canvas.height = 0
    return
  }
  const width = picture.naturalWidth || picture.width
  const height = picture.naturalHeight || picture.height
  const scale = Math.min(1, edge / Math.max(width, height))
  canvas.width = Math.max(1, Math.round(width * scale))
  canvas.height = Math.max(1, Math.round(height * scale))
  canvas.getContext("2d").drawImage(picture, 0, 0, canvas.width, canvas.height)
}

// Read the size before asking the browser to allocate a bitmap. As in
// BoardImage, skip whole JPEG segments so an embedded thumbnail cannot
// supply the dimensions of the main picture.
function artworkSize(bytes) {
  if (bytes.byteLength < 24) return null
  if (bytes.getUint32(0) === 0x89504e47 && bytes.getUint32(4) === 0x0d0a1a0a &&
      bytes.getUint32(8) === 13 && bytes.getUint32(12) === 0x49484452) {
    return [bytes.getUint32(16), bytes.getUint32(20)]
  }
  if (bytes.getUint16(0) !== 0xffd8) return null
  let offset = 2
  for (let count = 0; count < 1024 && offset + 4 < bytes.byteLength; count++) {
    if (bytes.getUint8(offset++) !== 0xff) return null
    while (offset < bytes.byteLength && bytes.getUint8(offset) === 0xff) offset++
    if (offset + 3 > bytes.byteLength) return null
    const marker = bytes.getUint8(offset++)
    const size = bytes.getUint16(offset)
    if (size < 2 || offset + size > bytes.byteLength) return null
    if ([0xc0, 0xc1, 0xc2].includes(marker) && size >= 11) {
      return [bytes.getUint16(offset + 5), bytes.getUint16(offset + 3)]
    }
    if (marker === 0xda || marker === 0xd9) return null
    offset += size
  }
  return null
}

async function localPicture(file, limits) {
  const size = artworkSize(new DataView(await file.arrayBuffer()))
  if (!size) return null
  const [width, height] = size
  if (!width || !height || Math.max(width, height) > limits.side || width * height > limits.pixels) return null
  return createImageBitmap(file)
}

function prepareArtwork(row, form, limits) {
  const input = row.querySelector('input[type="file"]')
  const remove = row.querySelector('input[type="checkbox"]')
  const saved = row.querySelector("img")
  const choice = row.querySelector(".artwork-choice")
  const thumb = choice.querySelector("canvas")
  const note = choice.querySelector("small")
  const drawings = form.querySelectorAll('canvas[data-picture="' + row.dataset.slot + '"]')
  let revision = 0

  function updateDrawing(source) {
    for (const canvas of drawings) drawArtwork(canvas, source, row.dataset.slot === "banner" ? 600 : 96)
  }

  function showSaved() {
    if (input.files.length) return
    const visible = saved?.naturalWidth && !remove?.checked
    updateDrawing(visible ? saved : null)
  }

  async function selectFile() {
    const current = ++revision
    const file = input.files[0]
    choice.hidden = !file
    row.classList.toggle("replacing", !!file)
    drawArtwork(thumb, null)
    note.textContent = ""
    if (!file) return showSaved()
    if (remove) remove.checked = false
    updateDrawing(null)
    if (file.size > limits.bytes) return
    const picture = await localPicture(file, limits).catch(() => null)
    try {
      if (revision !== current) return
      if (!picture) {
        note.textContent = note.dataset.error
        return
      }
      drawArtwork(thumb, picture, 192)
      updateDrawing(picture)
      note.textContent = note.dataset.selected + " · " + picture.width + " × " + picture.height
    } finally {
      picture?.close()
    }
  }

  saved?.addEventListener("load", showSaved)
  remove?.addEventListener("change", showSaved)
  input.addEventListener("change", selectFile)
  choice.querySelector("button").addEventListener("click", () => {
    input.value = ""
    input.dispatchEvent(new Event("change", { bubbles: true }))
    input.focus()
  })
  window.addEventListener("pageshow", selectFile)
  selectFile()
}

for (const area of document.querySelectorAll(".theme-artwork")) {
  const form = area.closest("form")
  const files = Array.from(area.querySelectorAll('input[type="file"]'))
  const limits = {
    bytes: Number(area.dataset.limit), pixels: Number(area.dataset.pixels), side: Number(area.dataset.side)
  }
  const warning = area.querySelector(".artwork-limit")

  function checkTotal() {
    const total = files.reduce((bytes, input) => bytes + (input.files[0]?.size || 0), 0)
    warning.hidden = total <= limits.bytes
    // The first field is always visible, even with More icon options shut.
    files[0].setCustomValidity(warning.hidden ? "" : warning.textContent)
  }

  for (const row of area.querySelectorAll(".package-image")) prepareArtwork(row, form, limits)
  area.querySelector(".artwork-hint").hidden = false
  area.addEventListener("change", checkTotal)
  window.addEventListener("pageshow", checkTotal)
  checkTotal()
}
