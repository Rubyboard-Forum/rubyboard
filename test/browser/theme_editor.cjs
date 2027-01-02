// Use a disposable English board with The Crate installed. The test only
// signs in and reads the saved settings. It blocks writes from the editor.
const { chromium, firefox, webkit } = require("playwright")
const assert = require("node:assert/strict")
const path = require("node:path")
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
  await page.route(base.origin + "/**", route => {
    if (route.request().method() === "GET") return route.continue()
    errors.push("The editor tried to send a request before save.")
    return route.abort()
  })
  const theme = page.locator(".extension-row").filter({ hasText: "The Crate" })
  await theme.getByText("Settings", { exact: true }).click()
  const banner = page.locator('#studio-example canvas[data-picture="banner"]')
  const drawing = () => banner.evaluate(el => el.toDataURL())
  const chooser = page.locator("#try-layout")
  const input = page.locator("#artwork_banner")
  const undo = page.locator('[data-slot="banner"] .artwork-choice button')
  const valid = () => page.locator(".package-editor").evaluate(form => form.checkValidity())
  await banner.waitFor()
  assert.equal(await chooser.inputValue(), "", "The starter should keep the owner's current choices")
  const pending = page.locator(".package-pending")
  const copy = page.locator(".package-copy button")
  const preview = page.locator("[data-tab-label]")
  const example = page.locator(".studio-drawing")
  assert.equal(await pending.isVisible(), false)
  assert.equal(await copy.isVisible(), true)
  for (const view of ["forum", "topic", "home"]) {
    await page.locator('[data-sample-page="' + view + '"]').click()
    assert.equal(await example.getAttribute("data-page"), view)
    assert.equal(await pending.isVisible(), false)
  }
  assert.equal(await example.getAttribute("data-entry"), "byline")
  const initial = await drawing()
  await page.locator("#remove_banner").check()
  await banner.waitFor({ state: "hidden" })
  assert.equal(await pending.isVisible(), true)
  assert.equal(await copy.isVisible(), false)
  assert.equal(await preview.getAttribute("target"), "_blank")
  await input.setInputFiles(path.resolve(__dirname, "../../app/assets/images/mountains.png"))
  await banner.waitFor()
  assert.notEqual(await drawing(), initial)
  assert.equal(await page.locator("#remove_banner").isChecked(), false)
  const themes = await chooser.locator("option").evaluateAll(items => items.map(o => o.value).filter(Boolean))
  for (const id of themes) {
    await chooser.selectOption(id)
    assert.equal(await valid(), true, id)
  }
  await page.locator("#extension_settings_accent").fill("#ffffff")
  assert.equal(await valid(), false)
  assert.match(await page.locator("#contrast-notes").innerText(), /Navigation/)
  await chooser.selectOption("common-room")
  assert.equal(await valid(), true)
  assert.equal(await input.evaluate(el => el.files.length), 1)
  await undo.click()
  assert.equal(await drawing(), initial)
  assert.equal(await input.evaluate(el => el.files.length), 0)

  await page.locator('[data-part="backing"]').selectOption("panel")
  assert.equal(await example.getAttribute("data-backing"), "panel")
  const background = await page.locator(".studio-title span").evaluate(el => getComputedStyle(el).backgroundColor)
  assert.equal(background, "rgb(255, 254, 250)")
  await page.locator('[data-part="authors"]').selectOption("right")
  assert.equal(await example.getAttribute("data-page"), "topic")
  await page.locator('[data-part="entry"]').selectOption("ledger")
  assert.equal(await example.getAttribute("data-entry"), "ledger")
  assert.equal(await example.getAttribute("data-page"), "topic")
  await page.locator('[data-part="topics"]').selectOption("extracts")
  assert.equal(await example.getAttribute("data-page"), "forum")
  await chooser.selectOption("saved")
  assert.equal(await pending.isVisible(), false)
  assert.equal(await copy.isVisible(), true)
  assert.equal(await preview.getAttribute("target"), "_self")
  const invalid = { name: "broken.png", mimeType: "image/png", buffer: Buffer.from("Not a picture") }
  await input.setInputFiles(invalid)
  await page.getByText(/No preview\./).waitFor()
  await input.setInputFiles({ ...invalid, buffer: Buffer.alloc(5 * 1024 * 1024 + 1) })
  assert.equal(await valid(), false)
  await undo.click()
  assert.equal(await valid(), true)
  assert.deepEqual(errors, [])
}

async function main() {
  const options = engine === chromium ? { executablePath: env.CHROME_BIN } : {}
  const browser = await engine.launch(options)
  try {
    await check(await browser.newPage({ viewport: { width: 390, height: 840 } }))
    console.log("Theme choices, contrast, pictures and undo passed.")
  } finally {
    await browser.close()
  }
}

main().catch(error => {
  console.error(error)
  process.exitCode = 1
})
