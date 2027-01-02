// Opt-in for a local disposable board. Set DISPOSABLE_TEST=yes, BASE_URL,
// TEST_FORUM, TEST_TOPIC, TEST_LOGIN and TEST_PASSWORD. The forum must allow
// topics, replies and photos, and the topic must have at least two posts.
// Set TEST_BROWSER to chromium (default), firefox or webkit.
// The test publishes a topic with a synthetic photo and replies to the topic.
const { chromium, firefox, webkit } = require('playwright');
const assert = require('node:assert/strict');
const path = require('node:path');

const base = process.env.BASE_URL;
const forum = Number(process.env.TEST_FORUM);
const topic = Number(process.env.TEST_TOPIC);
if (process.env.DISPOSABLE_TEST !== 'yes' || !base ||
    !['127.0.0.1', 'localhost', '[::1]'].includes(new URL(base).hostname) ||
    ![forum, topic].every(value => Number.isSafeInteger(value) && value > 0) ||
    !process.env.TEST_LOGIN || !process.env.TEST_PASSWORD) {
  throw Error('Use an isolated loopback URL and a synthetic forum, topic and login.');
}

async function signIn(page) {
  await page.goto(base + '/session/new');
  await page.locator('#email').fill(process.env.TEST_LOGIN);
  await page.locator('#password').fill(process.env.TEST_PASSWORD);
  await page.getByRole('button', { name: 'Sign in', exact: true }).click();
  await page.waitForURL(base + '/');
}

async function screenshot(page, name) {
  if (process.env.SCREENSHOT_DIR) {
    await page.locator('#reply').evaluate(composer => composer.scrollIntoView());
    await page.screenshot({path: path.join(process.env.SCREENSHOT_DIR, (process.env.TEST_BROWSER || 'chromium') + '-' + name)});
  }
}

(async () => {
  const engine = { chromium, firefox, webkit }[process.env.TEST_BROWSER || 'chromium'];
  if (!engine) throw new Error('Choose chromium, firefox or webkit.');
  const browser = engine !== chromium ? await engine.launch() : await chromium.launch({
    executablePath: process.env.CHROME_BIN,
    args: process.env.CHROME_NO_SANDBOX === 'yes' ? ['--no-sandbox'] : []
  });
  const errors = [];
  const page = await browser.newPage({ viewport: { width: 390, height: 844 }, isMobile: engine !== firefox, hasTouch: true });
  page.on('pageerror', error => errors.push(error.message));
  page.on('console', message => { if (message.type() === 'error') errors.push(message.text()); });
  page.setDefaultTimeout(7500);

  try {
    await signIn(page);
    const topicEntry = base + '/forums/' + forum + '/topics/new';
    await page.goto(topicEntry);
    assert.match(await page.title(), /New topic/);
    await page.getByRole('textbox', { name: 'Message', exact: true }).waitFor();
    await page.locator('.source-toggle').click();

    const title = 'Darkroom notes ' + Date.now();
    const lesson = 'Printing notes';
    const address = 'https://example.test/printing';
    await page.locator('#title').fill(title);
    await page.locator('#body').fill(lesson);
    await page.locator('#body').evaluate(body => body.select());
    await page.locator('[data-tool=link]').click();
    assert.equal(await page.locator('.link-text').inputValue(), lesson);
    assert.equal(await page.locator('#body').inputValue(), lesson);
    await page.locator('.link-url').fill(address);
    await page.locator('.link-url').press('Enter');
    const source = '[' + lesson + '](' + address + ')';
    assert.equal(await page.locator('#body').inputValue(), source);

    await page.locator('button[value=save]').click();
    await page.locator('.draft-state').filter({ hasText: 'Draft saved' }).waitFor();
    assert.equal(page.url(), topicEntry);
    await page.reload();
    assert.equal(await page.locator('#title').inputValue(), title);
    assert.equal(await page.locator('#body').inputValue(), source);

    await page.locator('.source-toggle').click();
    const action = await page.locator('#composer').evaluate(form => form.action);
    let releaseSave;
    const blockedSave = new Promise(resolve => { releaseSave = resolve; });
    await page.route(action, async route => {
      await blockedSave;
      await route.continue();
    }, { times: 1 });
    const firstSave = page.waitForRequest(request => request.url() === action && request.method() === 'POST');
    const updatedSource = source + '\n\nPaper grades and exposure.';
    try {
      await page.locator('#body').fill(source + '\n\nPaper grades.');
      await page.locator('button[value=save]').click();
      await firstSave;
      await page.locator('#body').fill(updatedSource);
    } finally {
      releaseSave();
    }
    await page.locator('.draft-state').filter({ hasText: 'Draft saved' }).waitFor();
    await page.reload();
    assert.equal(await page.locator('#body').inputValue(), updatedSource);

    const photo = path.resolve(__dirname, '../fixtures/files/landscape.png');
    const description = 'Two negatives on a light table';
    await page.getByText('Add a photo', { exact: true }).click();
    await page.locator('.compose-photo input[type=file]').setInputFiles(photo);
    await page.locator('.photo-description').fill(description);
    await page.getByRole('button', { name: 'Preview', exact: true }).click();
    await page.locator('#preview a[href="' + address + '"]').waitFor();
    await page.locator('#preview .inline-photo img[alt="' + description + '"]').waitFor();
    assert.equal(await page.locator('.editor-photo figcaption').textContent(), description);
    assert.doesNotMatch(await page.locator('.ProseMirror').innerText(), /\{\{photo:/);
    await page.locator('button[value=save]').click();
    await page.locator('.draft-state').filter({ hasText: 'Draft saved' }).waitFor();
    assert.equal(await page.locator('.compose-photo input[type=file]').evaluate(input => input.files.length), 0);
    await page.reload();
    await page.locator('.editor-photo img[alt="' + description + '"]').waitFor();
    assert.equal(await page.locator('.photo-description').inputValue(), description);
    await page.getByRole('button', { name: 'Preview', exact: true }).click();
    await page.locator('#preview .inline-photo img').waitFor();
    assert.equal(page.url(), topicEntry);
    assert.equal(await page.evaluate(() => document.documentElement.scrollWidth), 390);
    await screenshot(page, 'composer-preview-mobile.png');

    await page.locator('button[value=publish]').click();
    await page.waitForURL(/\/topics\/\d+$/);
    await page.getByRole('heading', { name: title }).waitFor();
    await page.locator('article .inline-photo img[alt="' + description + '"]').waitFor();

    const edit = page.locator('article').getByRole('link', { name: /^Edit(?: post by .+)?$/ });
    await edit.click();
    await page.locator('.source-toggle').click();
    await page.locator('#body').fill('Revised printing notes.');
    await page.getByRole('button', { name: 'Preview', exact: true }).click();
    await page.locator('#preview .body').getByText('Revised printing notes.').waitFor();
    await page.getByRole('button', { name: 'Save changes', exact: true }).click();
    await page.locator('article .body').getByText('Revised printing notes.').waitFor();
    assert.equal(await page.locator('article .post-photos img').count(), 1);

    await page.setViewportSize({ width: 1280, height: 900 });
    await page.goto(base + '/topics/' + topic);
    await page.locator('.ProseMirror').waitFor();
    await page.locator('.multi-quote input').nth(0).check();
    await page.locator('.multi-quote input').nth(1).check();
    await page.getByRole('button', { name: 'Quote selected (2)', exact: true }).click();
    await page.locator('.ProseMirror blockquote').nth(1).waitFor();
    assert.equal(await page.locator('.ProseMirror blockquote').count(), 2);
    await page.getByRole('button', { name: 'Preview', exact: true }).click();
    await page.locator('#preview blockquote').nth(1).waitFor();
    assert.equal(await page.locator('#preview blockquote').count(), 2);
    await screenshot(page, 'composer-preview-desktop.png');
    await page.locator('button[value=publish]').click();
    await page.waitForURL(/#post-/);
    assert.equal(await page.locator('article:target blockquote').count(), 2);
    assert.deepEqual(errors, []);
    console.log('Composer passed at 390px and 1280px: Source link, draft restore, photo preview, publication, author edit, separate quotes.');
  } finally {
    await browser.close();
  }
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
