// An ordinary account, an open topic and a full page of at least five short posts.
// The test changes this reader's place. Run it on a disposable board.
const { chromium, firefox, webkit } = require("playwright");
const assert = require("node:assert/strict");
const env = process.env;
const base = new URL(env.BASE_URL);
const engine = {chromium, firefox, webkit}[env.TEST_BROWSER || "chromium"];
if (env.DISPOSABLE_TEST !== "yes" || !engine || !env.TEST_LOGIN || !env.TEST_PASSWORD ||
    !["127.0.0.1", "localhost", "[::1]"].includes(base.hostname) || !["http:", "https:"].includes(base.protocol) ||
    !/^[1-9]\d*$/.test(env.TEST_TOPIC || "")) {
  throw Error("Use a disposable local board with a test member and topic.");
}

const topic = "/topics/" + env.TEST_TOPIC;
const errors = [];
async function signIn(browser) {
  const page = await browser.newPage({baseURL: base.origin, viewport: {width:390, height:844},
    isMobile: engine !== firefox, hasTouch: true});
  await page.route(url => url.origin !== base.origin, route => route.abort());
  page.on("pageerror", error => errors.push(error.message));
  await page.goto("/session/new");
  await page.locator("#email").fill(env.TEST_LOGIN);
  await page.locator("#password").fill(env.TEST_PASSWORD);
  await page.locator(".account-form [type=submit]").click();
  await page.waitForURL(base.origin + "/");
  return page;
}

async function resume(page, expected) {
  await page.goto(topic + "/unread");
  assert.equal(new URL(page.url()).hash, "#" + expected);
}

(async () => {
  const browser = await engine.launch(engine === chromium ? {executablePath: env.CHROME_BIN} : {});
  try {
    const phone = await signIn(browser);
    const second = await signIn(browser);
    await phone.goto(topic);
    const ids = await phone.locator("article[id^=post-]").evaluateAll(rows => rows.map(row => row.id));
    assert(ids.length >= 5, "Use a topic with five or more replies on page one.");
    const start = phone.locator("#" + ids[1]);
    await start.locator(".post-extra summary").click();
    await start.locator('form[action$="/unread"] button').click();
    await phone.waitForURL(/\/forums\/\d+/);
    await resume(phone, ids[1]);

    // Give intersecting posts time on screen, then jump without reading them.
    await phone.waitForTimeout(1250);
    await phone.evaluate(() => { location.hash = "reply"; });
    await phone.waitForTimeout(550);
    await phone.goto("/");
    await resume(second, ids[1]);

    await second.waitForResponse(response => response.request().method() === "PATCH" &&
      response.url().endsWith("/reading") && response.status() === 204, {timeout: 12000});
    await second.goto("/");
    await resume(phone, ids[2]);
    assert.deepEqual(errors, []);
    console.log("Jumped to the editor without losing the unread post. Reading it advanced one post across devices.");
  } finally {
    await browser.close();
  }
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
