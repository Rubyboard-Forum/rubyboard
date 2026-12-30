(() => {
  const status = document.querySelector("[data-activity]")
  if (!status) return

  async function check() {
    if (!document.hidden) {
      try {
        const response = await fetch(status.dataset.activity, {
          cache: "no-store", signal: AbortSignal.timeout(10000), redirect: "error"
        })
        if ([403, 404].includes(response.status)) return
        if (response.ok) {
          const { path } = await response.json()
          if (path && /^\/posts\/\d+$/.test(path)) {
            const link = document.createElement("a")
            link.href = path
            link.textContent = status.dataset.activityLabel
            status.replaceChildren(link)
            document.title = "• " + document.title
            return
          }
        }
      } catch {
        // A temporary disconnect should never interrupt a draft.
      }
    }
    setTimeout(check, 30000)
  }
  setTimeout(check, 30000)
})()
