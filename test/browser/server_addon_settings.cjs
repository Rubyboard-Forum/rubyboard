// Use a disposable English board with the server Pinboard add-on installed
// and a local owner configured for development sign-in.
const { chromium, firefox, webkit } = require("playwright")
const assert = require("node:assert/strict")
const env = process.env
const base = env.BASE_URL && new URL(env.BASE_URL)
const engine = { chromium, firefox, webkit }[env.TEST_BROWSER || "chromium"]

if (env.DISPOSABLE_TEST !== "yes" || !base || !engine || !env.TEST_LOGIN || !env.TEST_PASSWORD ||
    !["localhost", "127.0.0.1", "[::1]"].includes(base.hostname) || !["http:", "https:"].includes(base.protocol)) {
  throw Error("Use a disposable local board and a synthetic owner login.")
}

async function check(page) {
  const errors = []
  page.on("pageerror", error => errors.push(error.message))
  await page.route(url => url.origin !== base.origin, route => route.abort())
  await page.goto(base.origin + "/session/new")
  await page.locator("#email").fill(env.TEST_LOGIN)
  await page.locator("#password").fill(env.TEST_PASSWORD)
  await page.locator(".editor input[type=submit]").click()
  await page.locator(".account").waitFor()
  await page.goto(base.origin + "/admin/extensions")
  const pinboard = page.locator(".extension-row").filter({ has: page.getByText("Pinboard", { exact: true }) })
  await pinboard.getByRole("link", { name: "Settings", exact: true }).click()
  await page.waitForLoadState("load")
  const pending = page.locator(".package-pending")
  const heading = page.locator("#extension_settings_heading")
  const saved = await heading.inputValue()
  const canLeave = () => page.evaluate(() => window.dispatchEvent(new Event("beforeunload", { cancelable: true })))

  assert.equal(await page.locator(".package-copy").count(), 0)
  assert.equal(await pending.isVisible(), false)
  assert.equal(await canLeave(), true)
  await heading.fill(saved + " test")
  await pending.waitFor({ state: "visible" })
  assert.equal(await canLeave(), false, "Unsaved server settings should warn before leaving")
  await heading.fill(saved)
  await pending.waitFor({ state: "hidden" })
  assert.equal(await canLeave(), true)
  assert.deepEqual(errors, [], "Server package settings should produce no JavaScript errors")
}

async function main() {
  const options = engine === chromium ? { executablePath: env.CHROME_BIN } : {}
  const browser = await engine.launch(options)
  try {
    await check(await browser.newPage({ viewport: { width: 390, height: 840 } }))
    console.log("Server add-on settings track unsaved changes without a copy action.")
  } finally {
    await browser.close()
  }
}

main().catch(error => {
  console.error(error)
  process.exitCode = 1
})
