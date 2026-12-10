// WriteLockLookKit, scenario 3 runner: two editors and a reader in the back office, plus public reads, driven with Playwright.
// Env: SITE_URL, ADMIN_EMAIL, ADMIN_PASSWORD, EDITOR_B_EMAIL, EDITOR_B_PASSWORD, READER_C_EMAIL, READER_C_PASSWORD (never printed), STEP, OUT (default /out).
//   STEP=sort     editor A (admin) opens "WriteLockLookKit News", chooses "Sort children", and sorts all children by name
//                 ("Sort by field"). Editor B (Editors group) keeps saving "Another editor's page" in "WriteLockLookKit
//                 Other Site" until A's sort request has returned, as a busy editor would; then B saves once more.
//   STEP=sort-lb  the same sort on this server, with a second server on the same database. Editor B starts saving only
//                 after A's sort request has returned, and keeps saving for SAVE_AFTER_S seconds (default 45): any wait
//                 now comes from the other server, which reloads its caches when it processes the cache instruction.
//   STEP=control  editor B saves the same page with no sort running.
// Throughout STEP=sort and sort-lb, reader C (a second back-office session) and anonymous public requests run the probes
// in probes.js. Writes $OUT/a-saved when A confirms the sort. Each save, and A's sort request, appends one JSON line to
// $OUT/steps.jsonl; probe results go to $OUT/probes.jsonl and $OUT/readers.md; screenshots go to $OUT.
const { chromium, request } = require('playwright');
const fs = require('fs');
const { startProbes, summarise } = require('./probes');

const url = process.env.SITE_URL;
const out = process.env.OUT || '/out';
const step = process.env.STEP || 'sort';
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

async function root(page, rootName) {
  const roots = await api(page, 'tree/document/root?skip=0&take=50');
  const node = roots.items.find(i => (i.variants?.[0]?.name || i.name) === rootName);
  if (!node) { throw new Error(`root ${rootName} not found`); }
  return node;
}

async function childIds(page, parentId, skip, take) {
  return (await api(page, `tree/document/children?parentId=${parentId}&skip=${skip}&take=${take}`)).items.map(i => i.id);
}

async function findNode(page, rootName, depth) {
  let node = await root(page, rootName);
  for (let d = 0; d < depth; d++) {
    node = (await api(page, `tree/document/children?parentId=${node.id}&skip=0&take=1`)).items[0];
  }
  return { id: node.id, name: node.variants?.[0]?.name || node.name };
}

async function openEditor(browser, who, rootName, depth) {
  const context = await browser.newContext({ viewport: { width: 1400, height: 900 } });
  const page = await context.newPage();
  const saves = [];
  const sorts = [];
  page.on('response', async (r) => {
    const m = r.request().method();
    if (m === 'PUT' && /\/management\/api\/v1\/document\/[0-9a-f-]+$/.test(r.url())) { saves.push({ status: r.status() }); }
    if (m === 'PUT' && /\/management\/api\/v1\/document\/[0-9a-f-]+\/sort-children$/.test(r.url())) { sorts.push({ status: r.status(), at: Date.now() }); }
  });
  // Each session signs in as its own user: a second sign-in by the same user ends the first session.
  if (who === 'B') { await login(page, process.env.EDITOR_B_EMAIL, process.env.EDITOR_B_PASSWORD); }
  else if (who === 'C') { await login(page, process.env.READER_C_EMAIL, process.env.READER_C_PASSWORD); }
  else { await login(page, process.env.ADMIN_EMAIL, process.env.ADMIN_PASSWORD); }
  if (!rootName) { return { who, page, saves, sorts }; }
  const target = await findNode(page, rootName, depth);
  await page.goto(`${url}/umbraco/section/content/workspace/document/edit/${target.id}`, { waitUntil: 'networkidle', timeout: 60000 });
  await page.waitForTimeout(1500);
  log(`editor ${who} has "${target.name}" open`);
  return { who, page, saves, sorts, target };
}

async function editTitle(ed) {
  await ed.page.locator('umb-property:has-text("Title") input, [alias="title"] input').first()
    .fill(`Edited by editor ${ed.who} at ${new Date().toISOString().slice(11, 23)}`);
}

async function save(ed, label) {
  await editTitle(ed);
  const before = ed.saves.length;
  const t0 = Date.now();
  await ed.page.getByRole('button', { name: 'Save', exact: true }).first().click();
  // Long enough for a raised write timeout (WRITE_TIMEOUT up to 60 s).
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

async function startSortByName(a) {
  // The document's actions menu ("…" next to its name), not the publish options.
  await a.page.locator('umb-workspace-entity-action-menu uui-button').first().click();
  await a.page.waitForTimeout(800);
  await a.page.locator('uui-menu-item[label="Sort children…"]').first().click();
  await a.page.locator('[data-mark="sort-children-of-modal:tab-by-field"]').first().click({ timeout: 60000 });
  await a.page.waitForTimeout(800);
  // Descending, so that the new order is visible in the tree. (Either direction rewrites every child's sort order.)
  await a.page.locator('uui-select[label="Direction"] select').first().selectOption({ label: 'Descending' }).catch(() => log('direction left at its default'));
  await a.page.screenshot({ path: `${out}/${step}-A-1-sort-dialog.png` });
  await a.page.locator('uui-button[look="primary"][label="Sort"]').last().click();
}

async function setUpProbes(browser, a) {
  const c = await openEditor(browser, 'C', null, 0);
  const news = await root(a.page, 'WriteLockLookKit News');
  const other = await root(a.page, 'WriteLockLookKit Other Site');
  const inside = await childIds(a.page, news.id, 0, 400);
  const outside = (await childIds(a.page, other.id, 0, 201)).slice(1); // skip "Another editor's page" (the API pages by whole pages of take)
  const front = await request.newContext();
  await front.get(`${url}/umbraco/delivery/api/v2/content/item/${other.id}`); // warm the public "warm" page
  log(`reader C and public probes ready (${inside.length} pages inside the folder, ${outside.length} outside)`);
  return startProbes({
    out, step, url, bo: c.page.request, front, warmId: other.id,
    coldOutside: outside, coldInside: inside.slice(0, 300), boTreeParentId: other.id, boDocIds: inside.slice(300),
  });
}

(async () => {
  const browser = await chromium.launch();
  if (step === 'sort' || step === 'sort-lb') {
    const a = await openEditor(browser, 'A', 'WriteLockLookKit News', 0);
    const b = await openEditor(browser, 'B', 'WriteLockLookKit Other Site', 1);
    const probes = await setUpProbes(browser, a);
    await a.page.waitForTimeout(3000); // a few probe samples before the sort
    const t0 = Date.now();
    await startSortByName(a);
    probes.mark('window-start');
    log(`editor A confirmed "Sort children" by name on "${a.target.name}"`);
    record({ editor: 'A', label: 'sort-children-by-name-confirmed', page: a.target.name });
    fs.writeFileSync(`${out}/a-saved`, new Date().toISOString());
    await b.page.waitForTimeout(1000);
    if (step === 'sort') {
      // B keeps working while A's sort request is in flight (at most 15 attempts).
      for (let n = 1; n <= 15 && a.sorts.length === 0; n++) { await save(b, `during-sort-${n}`); }
    }
    for (let i = 0; i < 600 && a.sorts.length === 0; i++) { await a.page.waitForTimeout(500); }
    const s = a.sorts[0];
    record({ editor: 'A', label: 'sort-request-returned', page: a.target.name, sortStatus: s ? s.status : 'no response', elapsedMs: s ? s.at - t0 : null });
    log(`editor A's sort request returned HTTP ${s ? s.status : '?'} after ${s ? s.at - t0 : '?'} ms`);
    if (step === 'sort') {
      probes.mark('window-end');
      await a.page.waitForTimeout(3000);
      await a.page.screenshot({ path: `${out}/${step}-A-2-after-sort.png` });
      await save(b, 'after-sort');
    } else {
      // The other server picks up the cache instruction within its sync interval (5 s by default) and reloads.
      const until = Date.now() + 1000 * Number(process.env.SAVE_AFTER_S || 45);
      for (let n = 1; Date.now() < until; n++) { await save(b, `after-sort-${n}`); await b.page.waitForTimeout(700); }
      probes.mark('window-end');
    }
    await a.page.waitForTimeout(3000);
    await probes.stop();
    summarise(out);
  } else if (step === 'control') {
    await save(await openEditor(browser, 'B', 'WriteLockLookKit Other Site', 1), 'no-sort-running');
  } else {
    throw new Error(`unknown STEP ${step}`);
  }
  await browser.close();
})().catch((e) => { console.error(`[${step}] FAILED`, e.message); record({ error: e.message }); process.exit(1); });
