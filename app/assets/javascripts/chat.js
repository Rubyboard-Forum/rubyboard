document.querySelectorAll("[data-room]").forEach(log => {
  // Leave native form submission in place on older browsers.
  if (!window.fetch || !window.AbortSignal?.timeout) return
  const panel = log.closest(".board-widget")
  const note = panel.querySelector(".chat-status")
  const headers = { "X-Requested-With": "XMLHttpRequest" }
  let sequence = 0, closed = false, missed = 0, polling = false
  let showLatest = !panel.open
  if (panel.open) log.scrollTop = log.scrollHeight
  let etag = log.dataset.etag
  async function refresh(force = false) {
    if (!panel.open || document.hidden || closed || (polling && !force)) return
    polling = true
    const id = ++sequence
    try {
      const conditional = etag ? { ...headers, "If-None-Match": etag } : headers
      const response = await fetch(log.dataset.room, {
        headers: conditional, cache: "no-store", signal: AbortSignal.timeout(8000)
      })
      if (id !== sequence) return
      if (response.redirected || [403,404].includes(response.status)) {
        closed = true
        panel.remove()
        return
      }
      if (!response.ok && response.status !== 304) throw new Error()
      missed = 0
      if (note.textContent === note.dataset.offline) note.textContent = ""
      // Some browsers expose a revalidated response as a 200 with
      // the same tag. In either case leave the current rows in place.
      const nextTag = response.headers.get("ETag")
      if (response.status === 304 || (etag && nextTag === etag)) return
      const next = document.createElement("template")
      next.innerHTML = await response.text()
      if (id !== sequence) return
      const bottom = log.scrollHeight - log.clientHeight - log.scrollTop < 10
      const old = new Map(Array.from(log.querySelectorAll("[data-line]"), el => [el.dataset.line, el]))
      if (next.content.querySelector("[data-line]")) {
        log.querySelector(".empty-chat")?.remove()
        // Removing the most recent line can bring an older one back
        // into the visible window. Put it at the top, ahead of the rows
        // that are already in the right order and may own keyboard focus.
        let cursor = log.firstElementChild
        next.content.querySelectorAll("[data-line]").forEach(el => {
          const existing = old.get(el.dataset.line)
          if (existing) {
            cursor = existing.nextElementSibling
            // Keep focus on unchanged buttons. A rename or a permission
            // change may alter a row without changing its message ID.
            if (existing.textContent !== el.textContent) existing.replaceWith(el)
            old.delete(el.dataset.line)
          } else {
            log.insertBefore(el, cursor)
          }
        })
        old.forEach(el => el.remove())
      } else {
        log.replaceChildren(next.content)
      }
      etag = nextTag
      if (bottom) log.scrollTop = log.scrollHeight
    } catch {
      if (id === sequence && ++missed > 1) note.textContent = note.dataset.offline
    } finally {
      if (id === sequence) polling = false
    }
  }
  panel.addEventListener("submit", async event => {
    event.preventDefault()
    const form = event.target
    if (form.dataset.sending) return
    form.dataset.sending = "yes"
    const data = new FormData(form)
    try {
      const response = await fetch(form.action, { headers, method: "POST", body: data, redirect: "error", signal: AbortSignal.timeout(12000) })
      if (response.status === 422 && response.headers.get("content-type")?.startsWith("text/plain")) {
        note.textContent = await response.text()
        return
      }
      if (!response.ok) throw new Error()
      const input = form.elements.namedItem("body")
      if (input && input.value === data.get("body")) input.value = ""
      note.textContent = input ? note.dataset.sent : note.dataset.removed
      await refresh(true)
      if (input) log.scrollTop = log.scrollHeight
    } catch {
      note.textContent = note.dataset.failed
    } finally { delete form.dataset.sending }
  })
  panel.addEventListener("toggle", () => {
    if (!panel.open) return
    if (showLatest) {
      log.scrollTop = log.scrollHeight
      showLatest = false
    }
    refresh()
  })
  const timer = setInterval(() => {
    if (closed) clearInterval(timer)
    else refresh()
  }, 5000)
  document.addEventListener("visibilitychange", () => refresh())
})
