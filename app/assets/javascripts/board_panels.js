// Keep only the IDs and revisions of folded panels in this tab. The
// native disclosure still works if the browser blocks storage or scripts.
document.querySelectorAll("details[data-fold][id]").forEach(panel => {
  const key = "rubyboard:fold:" + panel.id
  const revision = panel.dataset.fold
  const linked = location.hash === "#" + panel.id

  try {
    if (!linked && sessionStorage.getItem(key) === revision) panel.open = false
  } catch {
    return
  }

  panel.addEventListener("toggle", () => {
    try {
      if (panel.open) sessionStorage.removeItem(key)
      else sessionStorage.setItem(key, revision)
    } catch {
      // The browser may allow reads and refuse writes.
    }
  })
})

function revealLinkedPanel() {
  const target = document.getElementById(location.hash.slice(1))
  if (target?.matches("details[data-fold]")) target.open = true
}

window.addEventListener("hashchange", revealLinkedPanel)
// Selecting the same shortcut again does not fire hashchange.
document.querySelectorAll('a[href^="#"]').forEach(link => {
  link.addEventListener("click", () => {
    if (link.hash === location.hash) revealLinkedPanel()
  })
})
