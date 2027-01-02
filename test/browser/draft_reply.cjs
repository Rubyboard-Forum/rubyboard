// Use a disposable English board with at least two pages of posts in a topic,
// open replies and an ordinary writer with no existing draft in that topic.
const { chromium, firefox, webkit } = require("playwright");
const assert = require("node:assert/strict");
const path = require("node:path");

const { DISPOSABLE_TEST, BASE_URL, TEST_TOPIC, TEST_LOGIN, TEST_PASSWORD, TEST_BROWSER = "chromium" } = process.env;
if (DISPOSABLE_TEST !== "yes" || !BASE_URL || !["127.0.0.1", "localhost", "[::1]"].includes(new URL(BASE_URL).hostname) ||
    !/^[1-9]\d*$/.test(TEST_TOPIC || "") || !TEST_LOGIN || !TEST_PASSWORD) {
  throw Error("Set DISPOSABLE_TEST=yes, loopback BASE_URL, TEST_TOPIC, TEST_LOGIN and TEST_PASSWORD.");
}

const topic = BASE_URL + "/topics/" + TEST_TOPIC;
const errors = [];
const saved = page => page.locator(".draft-state").filter({hasText: "Draft saved"}).waitFor();
const captions = page => page.locator(".editor-photo figcaption").allTextContents();

async function signIn(browser, width) {
  const page = await browser.newPage({viewport: {width, height: 900}, hasTouch: width < 500,
    isMobile: width < 500 && TEST_BROWSER !== "firefox"});
  page.setDefaultTimeout(10000);
  page.on("pageerror", error => errors.push(error.message));
  await page.goto(BASE_URL + "/session/new");
  await page.locator("#email").fill(TEST_LOGIN);
  await page.locator("#password").fill(TEST_PASSWORD);
  await page.getByRole("button", {name: "Sign in", exact: true}).click();
  await page.waitForURL(BASE_URL + "/");
  await page.goto(topic);
  await page.locator(".ProseMirror").waitFor();
  return page;
}

async function shot(page, name) {
  if (!process.env.SCREENSHOT_DIR) return;
  await page.screenshot({path: path.join(process.env.SCREENSHOT_DIR, TEST_BROWSER + "-" + name + ".png")});
}

(async () => {
  const engine = {chromium, firefox, webkit}[TEST_BROWSER];
  const browser = await engine.launch(engine === chromium ? {
    executablePath: process.env.CHROME_BIN,
    args: process.env.CHROME_NO_SANDBOX === "yes" ? ["--no-sandbox"] : []
  } : {});
  try {
    const desktop = await signIn(browser, 1280);
    const parent = await desktop.locator("article").first().getAttribute("id");
    const selection = await desktop.locator("article .body").first().evaluate(message => {
      const node = document.createTreeWalker(message, NodeFilter.SHOW_TEXT).nextNode();
      const range = document.createRange();
      range.setStart(node, 0);
      range.setEnd(node, Math.min(7, node.length));
      const selected = document.getSelection();
      selected.removeAllRanges();
      selected.addRange(range);
      return selected.toString().trim();
    });
    await desktop.locator(".quote-post").first().click();
    assert.equal((await desktop.locator(".ProseMirror blockquote p").last().innerText()).trim(), selection);
    await desktop.locator(".remove-quote").click();
    await desktop.locator(".reply-post").first().click();
    await desktop.locator(".multi-quote input").first().check();
    // Go straight to page two without waiting for autosave.
    await desktop.locator(".pages a[rel=next]").first().click();
    await desktop.waitForURL(/[?&]page=2/);
    await desktop.locator(".quote-numbers button").first().waitFor();
    assert.equal(await desktop.locator(".reply-target input").inputValue(), parent.slice(5));
    await desktop.locator(".multi-quote input").first().check();
    await saved(desktop);
    assert.equal(await desktop.locator(".quote-numbers button").count(), 2);

    const mobile = await signIn(browser, 390);
    assert.equal(await mobile.locator(".reply-target input").inputValue(), parent.slice(5));
    assert(await mobile.locator(".multi-quote input").first().isChecked());
    assert.equal(await mobile.locator(".quote-numbers button").count(), 2);
    await mobile.locator("#add-quotes").click();
    await mobile.locator(".ProseMirror blockquote").nth(1).waitFor();
    await mobile.locator(".ProseMirror").press("Control+End");
    await mobile.keyboard.type("My test print " + Date.now());
    await saved(mobile);
    assert.equal(await mobile.locator(".quote-numbers button").count(), 0);

    // Old tabs must keep local writing without overwriting the new draft.
    await desktop.locator(".ProseMirror").press("Control+End");
    await desktop.keyboard.type("The old tab");
    await desktop.locator("button[value=save]").click();
    await desktop.locator(".draft-state.problem").waitFor();
    assert.match(await desktop.locator("#body").inputValue(), /The old tab/);
    await desktop.close();

    const image = path.resolve(__dirname, "../fixtures/files/landscape.png");
    const descriptions = ["Coffee", "Shutter", "Negative", "Print"];
    await mobile.locator(".compose-photo summary").click();
    const upload = mobile.locator(".compose-photo input[type=file]");
    await upload.setInputFiles({name: "broken.png", mimeType: "image/png", buffer: Buffer.from("Not an image")});
    await mobile.locator(".upload-error").waitFor();
    await saved(mobile);
    await mobile.locator("button[value=publish]").click();
    await mobile.locator(".draft-state.problem").filter({hasText: "unsaved photo"}).waitFor();
    mobile.once("dialog", dialog => dialog.accept());
    await mobile.locator(".discard-image").click();
    await saved(mobile);
    await upload.setInputFiles(Array(4).fill(image));
    const fields = mobile.locator(".photo-description");
    for (const [index, alt] of descriptions.entries()) await fields.nth(index).fill(alt);
    await mobile.locator(".editor-photo img").nth(3).waitFor();
    await saved(mobile);
    assert.deepEqual(await captions(mobile), descriptions);
    assert(await mobile.locator(".compose-photo").isHidden());
    await mobile.locator(".compose-photo input[type=file]").setInputFiles(image);
    assert.match(await mobile.locator(".photo-feedback").innerText(), /four/);
    const rows = mobile.locator(".compose-image");
    await rows.nth(3).locator("[data-move=up]").click();
    assert.deepEqual(await captions(mobile), ["Coffee", "Shutter", "Print", "Negative"]);
    await rows.nth(2).locator("[data-move=unplace]").click();
    assert.deepEqual(await captions(mobile), ["Coffee", "Shutter", "Print"]);
    await saved(mobile);
    await mobile.reload();
    await mobile.locator(".editor-photo").nth(2).waitFor();
    assert.equal(await fields.count(), 4);
    assert.deepEqual(await captions(mobile), ["Coffee", "Shutter", "Print"]);
    assert.equal(await mobile.evaluate(() => document.documentElement.scrollWidth), 390);
    await fields.first().evaluate(input => input.scrollIntoView({block: "center"}));
    await shot(mobile, "draft-photos");
    mobile.once("dialog", dialog => dialog.accept());
    await rows.nth(1).locator(".discard-image").click();
    await saved(mobile);
    assert.equal(await fields.count(), 3);
    assert(await mobile.locator(".compose-photo").isVisible());
    await mobile.locator("button[value=preview]").click();
    await mobile.locator("#preview .preview-attachments img[alt=Negative]").waitFor();
    assert.equal(await mobile.locator("#preview .inline-photo img").count(), 2);
    assert.equal(await mobile.locator("#preview blockquote").count(), 2);
    assert.doesNotMatch(await mobile.locator(".ProseMirror").innerText(), /\{\{photo:/);
    await mobile.locator("button[value=publish]").click();
    await mobile.waitForURL(/#post-/);
    const post = mobile.locator("article:target");
    await post.locator(".post-photos img[alt=Negative]").waitFor();
    assert.equal(await post.locator(".inline-photo img").count(), 2);
    assert.equal(await post.locator("blockquote").count(), 2);
    assert.equal(await post.locator(".reply-link a").getAttribute("href"), "/posts/" + parent.slice(5));
    assert.deepEqual(errors, []);
    console.log("Cross-page and cross-device draft passed in " + TEST_BROWSER);
  } finally {
    await browser.close();
  }
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
