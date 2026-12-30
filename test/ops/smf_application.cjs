// Run only against the dedicated local synthetic SMF 2.1.8 application.
const { chromium } = require('playwright');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

assert.equal(process.env.DISPOSABLE_TEST, 'yes');
const base = new URL(process.env.SMF_APPLICATION_URL);
assert.equal(base.protocol, 'http:');
assert.equal(base.hostname, '127.0.0.1');
assert.equal(base.pathname, '/');
const state = process.argv[2];
const ids = JSON.parse(fs.readFileSync(path.join(state, 'ids.json')));
const adminPassword = process.env.SMF_TEST_ADMIN_PASSWORD;
const readerPassword = process.env.SMF_TEST_READER_PASSWORD;
assert(adminPassword && readerPassword);
const current = ['Amberlattice', 'Goldenlock', 'Indigolocker'];
const archived = ['zebraverdict', 'cobaltwarning', 'quartzreport', 'violetnote',
  'saffronrevision', 'onyxremoved', 'emberpending'];
const url = query => new URL('/index.php?' + query, base).href;
const topicURL = n => url('topic=' + ids.topic[n] + '.0');
const offLimits = 'appears to be either missing or off limits';
const errors = [];

async function checkPage(page) {
  const body = await page.locator('body').innerText();
  for (const word of archived) assert(!body.toLowerCase().includes(word), 'Protected history displayed');
  assert(!body.includes('Database Error'), 'Native application database error');
  return body;
}

async function submit(page, control) {
  assert.equal(await control.count(), 1);
  await Promise.all([page.waitForNavigation({ waitUntil: 'domcontentloaded' }), control.click()]);
}

async function login(page, name, password) {
  await new Promise(resolve => setTimeout(resolve, 3000));
  await page.goto(url('action=login'));
  await page.locator('#loginuser').fill(name);
  await page.locator('#loginpass').fill(password);
  await submit(page, page.locator('form#frmLogin').locator('input[type=submit],button[type=submit]').first());
  await page.waitForFunction(name => document.body.innerText.includes(name) && !document.querySelector('#frmLogin'), name);
  assert((await page.context().cookies()).some(cookie => cookie.name === 'SMFCookie11'), 'Native login failed');
}

async function adminVisit(page, action) {
  await page.goto(url(action));
  if (await page.locator('#admin_login').count()) {
    await page.locator('#admin_login input[type=password]').fill(adminPassword);
    await submit(page, page.locator('#admin_login input[type=submit]'));
  }
  await checkPage(page);
}

async function visitTopic(page, n, visible) {
  await page.goto(topicURL(n));
  const body = await checkPage(page);
  assert.equal(body.includes(current[n - 1]), visible);
  assert.equal(body.includes(offLimits), !visible);
  if (visible && n === 1) {
    assert(body.includes('Second public fixture reply'));
    assert(body.includes('Third fixture reply paginatecheck'));
    assert(body.includes('public café & <sample>'));
  }
  if (visible && n === 3) assert(body.includes('Staff-only followup secretpassage'));
}

async function maintenance(page) {
  await adminVisit(page, 'action=admin;area=maintain;sa=routine');
  await submit(page, page.locator('form[action*="area=repairboards"] input[type=submit]'));
  const fix = page.locator('a[href*="fixErrors"]');
  if (await fix.count()) {
    const repairText = await page.locator('body').innerText();
    assert(repairText.includes('subject cache'));
    console.log('Native integrity analysis detected repairable missing subject-cache entries');
    await submit(page, fix);
    await checkPage(page);
  }
  await adminVisit(page, 'action=admin;area=maintain;sa=routine');
  await submit(page, page.locator('form[action*="activity=recount"] input[type=submit]'));
  await checkPage(page);
  await adminVisit(page, 'action=admin;area=maintain;sa=members');
  await submit(page, page.locator('#membersRecountForm input[type=submit]'));
  await checkPage(page);
  console.log('Native analysis/repair and database/member recount submitted through the application');
  await adminVisit(page, 'action=admin;area=managesearch;sa=createmsgindex');
  await submit(page, page.locator('form[name=create_index] input[type=submit]'));
  for (let i = 0; i < 10 && await page.locator('form[name=autoSubmit]').count(); i++) {
    await submit(page, page.locator('form[name=autoSubmit] input[type=submit]'));
  }
  assert.equal(await page.locator('form[name=autoSubmit]').count(), 0);
  await adminVisit(page, 'action=admin;area=managesearch;sa=method');
  await page.locator('input[name=search_index][value=custom]').check();
  await submit(page, page.locator('#admin_form_wrapper input[name=save][type=submit]'));
  assert(await page.locator('input[name=search_index][value=custom]').isChecked());
  console.log('Built and enabled native custom search index');
}

async function search(page, term, expectedTopic, subjectOnly = false, staff = false) {
  // SMF deletes flood entries older than the integer-second limit (1s for
  // guests/members in this lab, 2s for administrators).
  await new Promise(resolve => setTimeout(resolve, staff ? 3100 : 2100));
  await page.goto(url('action=search2;search=' + encodeURIComponent(term) + (subjectOnly ? ';subject_only=1' : '')));
  const body = await page.locator('body').innerText();
  assert(!body.includes('Database Error'));
  assert(!body.includes('You are not allowed to search'));
  assert(!body.includes('Your last search was less'));
  assert.equal(body.includes('Sorry, no matches were found'), expectedTopic === null, body.slice(-1200));
  for (const n of [1, 2, 3]) {
    const links = page.locator('a[href*="topic=' + ids.topic[n] + '."]');
    assert.equal((await links.count()) > 0, expectedTopic === n, `Native search ${term}: topic ${n}, ${body.slice(-1800)}`);
  }
  // The input can echo the query; actual historical content must be absent.
  assert(!body.match(/archived (moderation|warning|report|staff)|protected (prior|removed|pending)/));
}

(async () => {
  const browser = await chromium.launch({ executablePath: process.env.CHROME_PATH,
    headless: true, args: ['--no-sandbox'] });
  async function newPage() {
    const page = await browser.newPage();
    page.on('pageerror', error => errors.push(error.message));
    await page.route('**/*', route => new URL(route.request().url()).origin === base.origin ? route.continue() : route.abort());
    return page;
  }
  try {
    const guest = await newPage();
    const reader = await newPage();
    const admin = await newPage();
    await login(admin, 'LabAdministrator', adminPassword);
    await login(reader, 'LabReader', readerPassword);
    if (process.env.SMF_APPLICATION_AFTER_REVIEW !== 'yes') {
      for (const n of [1, 2, 3]) {
        await visitTopic(guest, n, false);
        await visitTopic(reader, n, false);
        await visitTopic(admin, n, true);
      }
      console.log('Before review: all imported discussions held for guest and reader; visible to administrator');
      await maintenance(admin);
      await adminVisit(admin, 'action=admin;area=manageboards;sa=board;boardid=' + ids.forum[1]);
      for (const group of [-1, 0]) {
        const permission = admin.locator('input[name="groups[' + group + ']"][value="allow"]');
        assert.equal(await permission.count(), 1);
        assert(!(await permission.isChecked()));
        await permission.check();
      }
      await submit(admin, admin.locator('input[name=edit][type=submit]'));
    }
    for (const page of [guest, reader, admin]) {
      await visitTopic(page, 1, true);
      await visitTopic(page, 2, true);
      await visitTopic(page, 3, page === admin);
      await search(page, 'Amberlattice', 1, false, page === admin);
      await search(page, 'traversal', 1, true, page === admin);
      await search(page, 'Indigolocker', page === admin ? 3 : null, false, page === admin);
      await search(page, 'confidential', page === admin ? 3 : null, true, page === admin);
      for (const term of archived) await search(page, term, null, false, page === admin);
      console.log(`${page === admin ? 'Administrator' : page === reader ? 'Reader' : 'Guest'} passed native body/subject and historical-term searches`);
    }
    console.log('After review: public and locked threads render for all; private thread and its body/subject search remain administrator-only; seven historical terms invisible to every role');
    console.log('Page JS errors:', errors.length);
    assert.equal(errors.length, 0);
  } finally { await browser.close(); }
})().catch(error => { console.error(error.stack); process.exitCode = 1; });
