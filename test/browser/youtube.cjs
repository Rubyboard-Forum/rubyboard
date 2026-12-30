// Requires Playwright and a local Chromium browser. Every network request
// is intercepted locally, including clicks on the player control.
const { chromium } = require("playwright");
const assert = require("node:assert/strict");
const path = require("node:path");

(async () => {
  const browser = await chromium.launch({ executablePath: process.env.CHROME_BIN });
  try {
    const page = await browser.newPage({ offline: true });
    const requested = [];
    await page.route("**/*", route => {
      requested.push(route.request().url());
      return route.abort();
    });
    const id = "AbC_xYz-123";
    const watch = "https://www.youtube.com/watch?v=" + id;
    const link = (url, label = url) => '<a href="' + url + '">' + label + '</a>';
    const sources = [
      watch + "&amp;tracking=discard",
      "https://youtu.be/" + id + "?si=discard",
      "https://m.youtube.com/shorts/" + id,
      "https://youtube.com/live/" + id,
      "https://www.youtube.com/embed/" + id
    ];
    const ignored = [
      link("https://youtu.be.example.org/" + id), link("https://a@youtu.be/" + id),
      link("https://youtu.be:9000/" + id), link(watch + "z"), link(watch.slice(0, -1)),
      link(watch + "&amp;v=" + id), link("https://youtu.be/" + id + "/extra"),
      link("https://youtube.com/watch?v=hello%2Fworld"), link("http://youtu.be/" + id),
      link(watch, "Custom link"), "Before " + link(watch), link(watch) + " after",
      "<blockquote>" + link(watch) + "</blockquote>", "<code>" + link(watch) + "</code>"
    ];
    await page.setContent('<meta name="viewport" content="width=device-width">' +
      '<div class="body" id="valid">' + sources.map(src => link(src)).join("\n") + '</div>' +
      '<div class="body" id="ignored">' + ignored.join("\n") + '</div>' +
      '<template class="initial-document">' + link(watch) + '</template>' +
      '<div id="preview"><div class="body"></div></div>');
    await page.addStyleTag({ path: path.resolve(__dirname, "../../app/assets/stylesheets/youtube.css") });
    await page.addScriptTag({ path: path.resolve(__dirname, "../../app/assets/javascripts/youtube.js") });
    assert.equal(await page.locator("#valid button").count(), sources.length);
    assert.equal(await page.locator("#ignored button, iframe").count(), 0);
    assert.equal(await page.locator(".initial-document").evaluate(template => template.content.querySelectorAll("a").length), 1);
    await page.locator("#preview .body").evaluate((body, src) => { body.innerHTML = src; }, link(watch));
    await page.locator("#preview button").waitFor();
    assert.deepEqual(requested, []);
    const button = page.locator("#valid button").first();
    await button.press("Enter");
    const player = page.locator("iframe");
    const embed = "https://www.youtube-nocookie.com/embed/" + id;
    assert.equal(await player.getAttribute("src"), embed);
    assert.equal(await player.getAttribute("referrerpolicy"), "strict-origin");
    assert.equal(await button.getAttribute("aria-expanded"), "true");
    for (const width of [320, 390, 1280]) {
      await page.setViewportSize({ width, height: 800 });
      assert.ok((await player.boundingBox()).width <= width);
    }
    assert.ok(requested.every(url => url === embed));
    await button.press("Space");
    assert.equal(await player.count(), 0);
    console.log("YouTube link validation, disclosure, keyboard controls, responsive sizing and preview passed.");
  } finally {
    await browser.close();
  }
})().catch(error => { console.error(error); process.exitCode = 1; });
