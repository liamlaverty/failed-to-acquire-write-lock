// WriteLockLookKit, scenario 4 runner: two editors and a reader in the back office, plus public reads, driven with Playwright.
// Env: SITE_URL, ADMIN_EMAIL, ADMIN_PASSWORD, EDITOR_B_EMAIL, EDITOR_B_PASSWORD, READER_C_EMAIL, READER_C_PASSWORD (never printed), STEP, OUT (default /out).
//   STEP=doctype  editor A (admin) opens the document type "WriteLockLookKit Page" (Settings), turns on "Allow vary by
//                 culture" and saves. Editor B (Editors group) keeps saving "Another editor's page", a page of a
//                 DIFFERENT document type in "WriteLockLookKit Other Site", until A's save has returned; then B saves
//                 once more. Writes $OUT/a-saved when A clicks Save.
//   STEP=control  editor B saves the same page with no document type save running.
// During STEP=doctype, reader C (a second back-office session) and anonymous public requests run the probes in
// probes.js. Each save appends one JSON line to $OUT/steps.jsonl; probe results go to $OUT/probes.jsonl and
// $OUT/readers.md; screenshots go to $OUT.
const { chromium, request } = require('playwright');
const fs = require('fs');
const { startProbes, summarise } = require('./probes');

const url = process.env.SITE_URL;
const out = process.env.OUT || '/out';
const step = process.env.STEP || 'doctype';
const record = (o) => fs.appendFileSync(`${out}/steps.jsonl`, JSON.stringify({ step, at: new Date().toISOString(), ...o }) + '\n');
const log = (...a) => console.log(`[${step}]`, ...a);

async function login(page, email, password) {
  await page.goto(`${url}/umbraco`, { waitUntil: 'networkidle', timeout: 60000 });
  await page.locator('input[name="username"]').first().fill(email);
  const pass = page.locator('input[name="password"]').first();
  await pass.fill(password);
  await pass.press('Enter');
  await page.waitForURL(/section\/content/, { timeout: 60000 });
}

async function api(page, path) {
  // Umbraco 17 keeps the access token in an HTTP-only cookie; the back office sends a placeholder bearer token.
  const r = await page.request.get(`${url}/umbraco/management/api/v1/${path}`, { headers: { Authorization: 'Bearer [redacted]' } });
  if (!r.ok()) { throw new Error(`GET ${path} -> ${r.status()}`); }
  return r.json();
}

async function rootNode(page, rootName) {
  const roots = await api(page, 'tree/document/root?skip=0&take=50');
  const node = roots.items.find(i => (i.variants?.[0]?.name || i.name) === rootName);
  if (!node) { throw new Error(`root ${rootName} not found`); }
  return node;
}

async function childIds(page, parentId, skip, take) {
  return (await api(page, `tree/document/children?parentId=${parentId}&skip=${skip}&take=${take}`)).items.map(i => i.id);
}

async function newSession(browser, who) {
  const context = await browser.newContext({ viewport: { width: 1400, height: 900 } });
  const page = await context.newPage();
  const saves = [];
  const typeSaves = [];
  page.on('response', async (r) => {
    const m = r.request().method();
    if (m === 'PUT' && /\/management\/api\/v1\/document\/[0-9a-f-]+$/.test(r.url())) { saves.push({ status: r.status() }); }
    if (m === 'PUT' && /\/management\/api\/v1\/document-type\/[0-9a-f-]+$/.test(r.url())) { typeSaves.push({ status: r.status(), at: Date.now() }); }
  });
  // Each session signs in as its own user: a second sign-in by the same user ends the first session.
  if (who === 'B') { await login(page, process.env.EDITOR_B_EMAIL, process.env.EDITOR_B_PASSWORD); }
  else if (who === 'C') { await login(page, process.env.READER_C_EMAIL, process.env.READER_C_PASSWORD); }
  else { await login(page, process.env.ADMIN_EMAIL, process.env.ADMIN_PASSWORD); }
  return { who, page, saves, typeSaves };
}

async function openPage(browser, who) {
  const ed = await newSession(browser, who);
  const other = await rootNode(ed.page, 'WriteLockLookKit Other Site');
  const first = (await api(ed.page, `tree/document/children?parentId=${other.id}&skip=0&take=1`)).items[0];
  ed.target = { id: first.id, name: first.variants?.[0]?.name || first.name };
  await ed.page.goto(`${url}/umbraco/section/content/workspace/document/edit/${ed.target.id}`, { waitUntil: 'networkidle', timeout: 60000 });
  await ed.page.waitForTimeout(1500);
  log(`editor ${who} has "${ed.target.name}" open`);
  return ed;
}

async function openDocumentType(browser, who, typeName) {
  const ed = await newSession(browser, who);
  const types = await api(ed.page, 'tree/document-type/root?skip=0&take=100');
  const t = types.items.find(i => i.name === typeName);
  if (!t) { throw new Error(`document type ${typeName} not found`); }
  ed.target = { id: t.id, name: t.name };
  await ed.page.goto(`${url}/umbraco/section/settings/workspace/document-type/edit/${t.id}/view/settings`, { waitUntil: 'networkidle', timeout: 60000 });
  await ed.page.waitForTimeout(2000);
  log(`editor ${who} has document type "${t.name}" open (Settings)`);
  return ed;
}

async function save(ed, label) {
  await ed.page.locator('umb-property:has-text("Title") input, [alias="title"] input').first()
    .fill(`Edited by editor ${ed.who} at ${new Date().toISOString().slice(11, 23)}`);
  const before = ed.saves.length;
  const t0 = Date.now();
  await ed.page.getByRole('button', { name: 'Save', exact: true }).first().click();
  // Long enough for a raised write timeout (up to 60 s).
  for (let i = 0; i < 360 && ed.saves.length === before; i++) { await ed.page.waitForTimeout(250); }
  const ms = Date.now() - t0;
  await ed.page.waitForTimeout(800);
  const res = ed.saves[before] || { status: 'no response within 90 s' };
  const toasts = (await ed.page.locator('uui-toast-notification').allInnerTexts().catch(() => [])).map(t => t.replace(/\s+/g, ' ').slice(0, 300));
  await ed.page.screenshot({ path: `${out}/${step}-${ed.who}-${label}.png` });
  log(`editor ${ed.who} saved "${ed.target.name}" (${label}): HTTP ${res.status} after ${ms} ms`);
  record({ editor: ed.who, label, page: ed.target.name, saveStatus: res.status, elapsedMs: ms, notifications: toasts });
  return res.status;
}

async function setUpProbes(browser, a) {
  const c = await newSession(browser, 'C');
  const site = await rootNode(a.page, 'WriteLockLookKit Demo Site');
  const other = await rootNode(a.page, 'WriteLockLookKit Other Site');
  const inside = [];
  for (const sectionId of await childIds(a.page, site.id, 0, 20)) {
    inside.push(...await childIds(a.page, sectionId, 0, 100));
    if (inside.length >= 400) { break; }
  }
  const outside = (await childIds(a.page, other.id, 0, 201)).slice(1); // skip "Another editor's page" (the API pages by whole pages of take)
  const front = await request.newContext();
  await front.get(`${url}/umbraco/delivery/api/v2/content/item/${other.id}`); // warm the public "warm" page
  log(`reader C and public probes ready (${inside.length} pages of the edited type, ${outside.length} of another type)`);
  return startProbes({
    out, step, url, bo: c.page.request, front, warmId: other.id,
    coldOutside: outside, coldInside: inside.slice(0, 300), boTreeParentId: other.id, boDocIds: inside.slice(300),
  });
}

(async () => {
  const browser = await chromium.launch();
  if (step === 'doctype') {
    const a = await openDocumentType(browser, 'A', 'WriteLockLookKit Page');
    const b = await openPage(browser, 'B');
    const probes = await setUpProbes(browser, a);
    await a.page.waitForTimeout(3000); // a few probe samples before the save
    await a.page.locator('umb-property-layout[alias="VaryByCulture"] uui-toggle').first().click();
    await a.page.waitForTimeout(500);
    await a.page.screenshot({ path: `${out}/${step}-A-1-vary-by-culture-on.png` });
    const t0 = Date.now();
    await a.page.getByRole('button', { name: 'Save', exact: true }).first().click();
    probes.mark('window-start');
    log(`editor A saved document type "${a.target.name}" with "Allow vary by culture" turned on`);
    record({ editor: 'A', label: 'document-type-save-clicked', page: a.target.name });
    fs.writeFileSync(`${out}/a-saved`, new Date().toISOString());
    // If the back office asks to confirm the variation change, confirm it (in parallel: B starts saving at once,
    // because the save takes the content write lock at its first database access).
    const confirmed = (async () => {
      await a.page.waitForTimeout(1500);
      const confirm = a.page.locator('uui-dialog uui-button[look="primary"], umb-confirm-modal uui-button[look="primary"]');
      if (await confirm.count()) { await confirm.last().click(); log('editor A confirmed the change'); }
    })();
    for (let n = 1; n <= 20 && a.typeSaves.length === 0; n++) { await save(b, `during-type-save-${n}`); }
    await confirmed;
    // After its transaction, A's request still refreshes caches for every page of the type: allow up to 10 minutes.
    for (let i = 0; i < 1200 && a.typeSaves.length === 0; i++) { await a.page.waitForTimeout(500); }
    const s = a.typeSaves[0];
    probes.mark('window-end');
    record({ editor: 'A', label: 'document-type-save-returned', page: a.target.name, typeSaveStatus: s ? s.status : 'no response', elapsedMs: s ? s.at - t0 : null });
    log(`editor A's document type save returned HTTP ${s ? s.status : '?'} after ${s ? s.at - t0 : '?'} ms`);
    await a.page.waitForTimeout(3000);
    await a.page.screenshot({ path: `${out}/${step}-A-2-after-save.png` });
    await save(b, 'after-type-save');
    await probes.stop();
    summarise(out);
  } else if (step === 'control') {
    await save(await openPage(browser, 'B'), 'no-type-save-running');
  } else {
    throw new Error(`unknown STEP ${step}`);
  }
  await browser.close();
})().catch((e) => { console.error(`[${step}] FAILED`, e.message); record({ error: e.message }); process.exit(1); });
