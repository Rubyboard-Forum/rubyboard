(() => {
  const menu = document.querySelector("details.account")
  if (!menu) return

  const dismissOutside = event => {
    if (menu.open && !menu.contains(event.target)) menu.open = false
  }
  document.addEventListener("focusin", dismissOutside)
  document.addEventListener("pointerdown", dismissOutside)
  menu.addEventListener("keydown", event => {
    if (event.key !== "Escape" || !menu.open) return
    menu.open = false
    menu.querySelector("summary").focus()
  })
})()

{
  const index = document.querySelector("details.acp-index")
  if (index) {
    const narrow = window.matchMedia("(max-width: 62rem)")
    index.open = !narrow.matches
    narrow.addEventListener("change", () => {
      if (!index.contains(document.activeElement)) index.open = !narrow.matches
    })
  }
}
