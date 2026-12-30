// Run with Playwright and Chromium. All pages, scripts and replies come
// from this test, so it never needs a real account or an external server.
const { chromium } = require("playwright")
const assert = require("node:assert/strict")
const path = require("node:path")

async function exercise(browser) {
  const page = await browser.newPage({ viewport: { width: 360, height: 720 } })
  const errors = []
  page.on("pageerror", error => errors.push(error.message))
  page.setDefaultTimeout(5000)
  await page.clock.install()
  const origin = "https://board.test"
  let requests = 0
  let revision = "first"
  let author = "Moth"

  await page.route("**/*", route => {
    const url = new URL(route.request().url())
    assert.equal(url.origin, origin)
    if (url.pathname === "/lines") {
      requests++
      const etag = 'W/"' + author + '"'
      const headers = { ETag: etag, "Cache-Control": "no-store" }
      if (route.request().headers()["if-none-match"] === etag) {
        return route.fulfill({ status: 304, headers })
      }
      return route.fulfill({ headers, contentType: "text/html", body: '<p data-line="2">' + author + ' replied</p>' })
    }
    if (["/board_panels.js", "/chat.js"].includes(url.pathname)) {
      return route.fulfill({ path: path.join(__dirname, "../../app/assets/javascripts", url.pathname) })
    }
    return route.fulfill({ contentType: "text/html", body: `<!doctype html>
      <script src="/board_panels.js" defer></script>
      <script src="/chat.js" defer></script>
      <a href="#room-8">Jump to chat</a>
      <details id="category_1" data-fold open><summary>Club</summary>Announcements</details>
      <details id="room-8" class="board-widget" data-fold="${revision}" open>
        <summary>Chat</summary><div data-room="/lines"></div><p class="chat-status"></p>
      </details>` })
  })

  const summary = page.locator("#room-8 summary")
  const room = page.locator("#room-8")
  const open = () => room.evaluate(panel => panel.open)
  const folded = () => page.waitForFunction(() => sessionStorage.getItem("rubyboard:fold:room-8") !== null)
  await page.goto(origin)
  await page.locator("#category_1 summary").click()
  await summary.press("Enter")
  await folded()
  const before = requests
  await page.clock.fastForward(11000)
  assert.equal(requests, before, "folded chat still polling")
  await page.reload()
  assert.equal(await open(), false)
  assert.equal(await page.locator("#category_1").evaluate(panel => panel.open), false)
  await page.clock.fastForward(6000)
  assert.equal(requests, before, "reloading forgot the fold")

  await page.getByText("Jump to chat").click()
  await page.locator("[data-line]").waitFor()
  assert.ok(await open())
  assert.ok(requests > before, "reopening should refresh chat")
  const unchanged = page.waitForResponse(response => response.status() === 304)
  await page.clock.fastForward(5200)
  await unchanged
  assert.equal(await page.locator("[data-line]").innerText(), "Moth replied")
  author = "Maple"
  await page.clock.fastForward(5200)
  await page.getByText("Maple replied").waitFor()

  await summary.press("Space")
  await folded()
  revision = "edited"
  await page.goto(origin + "/revised")
  assert.ok(await open(), "changed settings must be visible")
  await summary.click()
  await folded()
  await page.goto(origin + "/new#room-8")
  assert.ok(await open(), "following a room link must reveal it")

  await summary.click()
  await folded()
  await page.getByText("Jump to chat").click()
  assert.ok(await open(), "the same link should reopen a folded panel")

  await page.addInitScript(() => Object.defineProperty(window, "sessionStorage", {
    get() { throw new DOMException("Storage unavailable", "SecurityError") }
  }))
  await page.goto(origin + "/private")
  await summary.click()
  assert.equal(await open(), false)
  await page.getByText("Jump to chat").click()
  await page.locator("[data-line]").waitFor()
  assert.deepEqual(errors, [])
}

async function main() {
  const browser = await chromium.launch({ executablePath: process.env.CHROME_BIN })
  try {
    await exercise(browser)
    console.log("Board panels, direct links and chat polling passed.")
  } finally {
    await browser.close()
  }
}

main().catch(error => {
  console.error(error)
  process.exitCode = 1
})
