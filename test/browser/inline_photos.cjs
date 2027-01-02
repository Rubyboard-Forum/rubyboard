// Opt-in: use only a local disposable RubyBoard and the synthetic fixture
// described in docs/members/inline-photos.md. Requires Playwright and Chromium.
const { chromium } = require('playwright');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const base = process.env.BASE_URL;
if (process.env.DISPOSABLE_TEST !== 'yes' || !base || !['127.0.0.1','localhost','[::1]'].includes(new URL(base).hostname))
  throw Error('Set DISPOSABLE_TEST=yes and BASE_URL to your isolated loopback URL');
const data = Object.fromEntries(['topic','post','photo'].map(key => [key, Number(process.env['TEST_'+key.toUpperCase()])]));
if (!Object.values(data).every(value => Number.isSafeInteger(value) && value > 0) || !process.env.TEST_LOGIN || !process.env.TEST_PASSWORD)
  throw Error('Set TEST_TOPIC, TEST_POST, TEST_PHOTO, TEST_LOGIN and TEST_PASSWORD');
const evidence = process.env.SCREENSHOT_DIR;
const screenshot = async (page,name) => {if (evidence) await page.screenshot({path:path.join(evidence,name),fullPage:true});};
const marker = `{{photo:${data.photo}}}`;
const editUrl = `/posts/${data.post}/edit`;
async function signin(p) {
  await p.goto(base+'/session/new');
  await p.locator('#email').fill(process.env.TEST_LOGIN);
  await p.locator('#password').fill(process.env.TEST_PASSWORD);
  await p.getByRole('button',{name:'Sign in',exact:true}).click();
  await p.waitForURL(base+'/');
}
(async()=> {
 const browser = await chromium.launch({executablePath:process.env.CHROME_BIN,headless:true,
   args:process.env.CHROME_NO_SANDBOX === 'yes' ? ['--no-sandbox'] : []});
 const errors = [];
 const page = await browser.newPage({viewport:{width:1280,height:900}});
 page.on('pageerror',error=> errors.push(error.message));
 try {
  await signin(page);
  await page.goto(base+editUrl);
  await page.locator('.ProseMirror').waitFor();
  assert.match(await page.title(),/Edit post/);
  await page.locator('.source-toggle').click();
  const original = await page.locator('#body').inputValue();
  await page.locator('#body').evaluate(el=>{el.focus();el.setSelectionRange(0,6);});
  await page.locator('.visual-toggle').click();
  await page.locator('.ProseMirror').waitFor();
  assert.equal(await page.evaluate(()=>window.getSelection().toString()),'Before');
  await page.evaluate(()=>{
    const p = [...document.querySelectorAll('.ProseMirror p')].find(el=>el.textContent.startsWith('After'));
    const r=document.createRange();r.setStart(p.firstChild,0);r.setEnd(p.firstChild,5);
    const s=window.getSelection();s.removeAllRanges();s.addRange(r);
  });
  await page.waitForTimeout(100);
  await page.locator('.source-toggle').click();
  assert.equal(await page.locator('#body').inputValue(),original);
  assert.equal(await page.locator('#body').evaluate(el=>el.value.slice(el.selectionStart,el.selectionEnd)),'After');
  await page.locator('#body').evaluate(el=>{const i=el.value.indexOf('\n')+1;el.setSelectionRange(i,i);});
  await page.locator('[data-inline-photo]').click();
  const source = await page.locator('#body').inputValue();
  assert(source.includes(`\n${marker}\n`));
  await page.locator('button[value=preview]').click();
  await page.locator('#preview .inline-photo img').waitFor();
  assert(await page.locator('#preview .inline-photo img').evaluate(img=>img.complete && img.naturalWidth>0));
  await screenshot(page,'inline-editor-desktop.png');
  await page.getByRole('button',{name:'Save changes'}).click();
  await page.locator(`#post-${data.post} .body .inline-photo img`).waitFor();
  assert.equal(await page.locator(`#post-${data.post} .post-photos img`).count(),0);
  await screenshot(page,'inline-thread-desktop.png');
  await page.goto(base+editUrl);
  await page.locator('.ProseMirror').waitFor();
  await page.locator('.editor-photo img').waitFor();
  assert.doesNotMatch(await page.locator('.ProseMirror').innerText(), /\{\{photo:/);
  await page.locator('.ProseMirror').click();
  await page.keyboard.press('Control+End');await page.keyboard.type(' A note.');
  await page.locator('.source-toggle').click();
  assert((await page.locator('#body').inputValue()).includes(marker));
  await page.getByRole('button',{name:'Save changes'}).click();
  await page.locator(`#post-${data.post} .body .inline-photo img`).waitFor();
  await page.locator('.quote-post').click();
  await page.locator('.ProseMirror blockquote').first().waitFor();
  const author = (await page.locator('article .post-author strong').first().innerText()).trim();
  assert((await page.locator('#body').inputValue()).includes(`${author} wrote`));
  const png = [...fs.readFileSync(path.resolve(__dirname,'../../public/icon.png'))];
  await page.locator('.ProseMirror').evaluate((el,bytes)=>{
    const transfer=new DataTransfer();transfer.items.add(new File([new Uint8Array(bytes)],'clipboard.png',{type:'image/png'}));
    el.dispatchEvent(new ClipboardEvent('paste',{clipboardData:transfer,bubbles:true,cancelable:true}));
  },png);
  await page.locator('.photo-description').waitFor();
  assert(await page.evaluate(()=>document.activeElement?.matches('.photo-description')));
  await page.locator('.photo-description').fill('Pasted fixture');
  await page.locator('.editor-photo img[alt="Pasted fixture"]').waitFor();
  await page.locator('.draft-state').filter({hasText:'Draft saved'}).waitFor();
  const quoted = await page.locator('#body').inputValue();
  const mobile = await browser.newPage({viewport:{width:390,height:844},isMobile:true,hasTouch:true});
  mobile.on('pageerror',error=>errors.push(error.message));
  await signin(mobile);
  await mobile.goto(base+`/topics/${data.topic}`);
  await mobile.locator('.ProseMirror').waitFor();
  assert.equal(await mobile.locator('#body').inputValue(),quoted);
  await mobile.locator('.editor-photo img[alt="Pasted fixture"]').waitFor();
  assert.equal(await mobile.locator('.photo-description').inputValue(), 'Pasted fixture');
  assert.equal(await mobile.locator('.compose-photo input[type=file]').evaluate(el=>el.files.length),0);
  assert.equal(await mobile.evaluate(()=>document.documentElement.scrollWidth),390);
  await screenshot(mobile,'inline-thread-mobile.png');
  assert.deepEqual(errors,[]);
  console.log('Chrome passed desktop and 390px mobile: selection, exact source, inline placement, preview, publication, quote, image paste and draft restore');
 } finally {await browser.close()}
})().catch(err=>{console.error(err.stack);process.exitCode=1;});
