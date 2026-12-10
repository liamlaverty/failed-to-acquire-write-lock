// WriteLockLookKit, scenario 1 runner: two editors in the back office, driven with Playwright.
// Env: SITE_URL, ADMIN_EMAIL, ADMIN_PASSWORD, EDITOR_B_EMAIL, EDITOR_B_PASSWORD (never printed), STEP, OUT (default /out).
//   STEP=branch   editor A (admin) opens "WriteLockLookKit Demo Site" and chooses "Publish with descendants"; editor B
//                 (Editors group) saves "Another editor's page" in "WriteLockLookKit Other Site" straight after. Then,
//                 once A's publish has finished, B saves again. Writes $OUT/a-saved when A confirms the publish.
//   STEP=control  editor B saves the same page with no publish running.
// Each save appends one JSON line to $OUT/steps.jsonl; screenshots go to $OUT.
const { chromium } = require('playwright');
const fs = require('fs');

const url = process.env.SITE_URL;
const out = process.env.OUT || '/out';
const step = process.env.STEP || 'branch';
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

async function findNode(page, rootName, depth) {
  const roots = await api(page, 'tree/document/root?skip=0&take=50');
  let node = roots.items.find(i => (i.variants?.[0]?.name || i.name) === rootName);
  if (!node) { throw new Error(`root ${rootName} not found`); }
  for (let d = 0; d < depth; d++) {
    const kids = await api(page, `tree/document/children?parentId=${node.id}&skip=0&take=1`);
    node = kids.items[0];
  }
  return { id: node.id, name: node.variants?.[0]?.name || node.name };
}

async function openEditor(browser, who, rootName, depth, edit) {
  const context = await browser.newContext({ viewport: { width: 1400, height: 900 } });
  const page = await context.newPage();
  const saves = [];
  page.on('response', async (r) => {
    if (r.request().method() === 'PUT' && /\/management\/api\/v1\/document\/[0-9a-f-]+$/.test(r.url())) {
      saves.push({ status: r.status() });
    }
  });
  if (who === 'A') { await login(page, process.env.ADMIN_EMAIL, process.env.ADMIN_PASSWORD); }
  else { await login(page, process.env.EDITOR_B_EMAIL, process.env.EDITOR_B_PASSWORD); }
  const target = await findNode(page, rootName, depth);
  await page.goto(`${url}/umbraco/section/content/workspace/document/edit/${target.id}`, { waitUntil: 'networkidle', timeout: 60000 });
  await page.waitForTimeout(1500);
  if (edit) {
    await page.locator('umb-property:has-text("Title") input, [alias="title"] input').first()
      .fill(`Edited by editor ${who} at ${new Date().toISOString().slice(11, 19)}`);
  }
  log(`editor ${who} has "${target.name}" open${edit ? ' and edited' : ''}`);
  return { who, page, saves, target };
}

async function save(ed, label) {
  const before = ed.saves.length;
  const t0 = Date.now();
  await ed.page.getByRole('button', { name: 'Save', exact: true }).first().click();
  for (let i = 0; i < 120 && ed.saves.length === before; i++) { await ed.page.waitForTimeout(250); }
  await ed.page.waitForTimeout(1500);
  const ms = Date.now() - t0;
  const res = ed.saves[before] || { status: 'no response within 30 s' };
  const toasts = (await ed.page.locator('uui-toast-notification').allInnerTexts().catch(() => [])).map(t => t.replace(/\s+/g, ' ').slice(0, 300));
  await ed.page.screenshot({ path: `${out}/${step}-${ed.who}-${label}.png` });
  log(`editor ${ed.who} saved "${ed.target.name}" (${label}): HTTP ${res.status} after ${ms} ms`);
  record({ editor: ed.who, label, page: ed.target.name, saveStatus: res.status, elapsedMs: ms, notifications: toasts });
}

(async () => {
  const browser = await chromium.launch();
  if (step === 'branch') {
    const a = await openEditor(browser, 'A', 'WriteLockLookKit Demo Site', 0, false);
    const b = await openEditor(browser, 'B', 'WriteLockLookKit Other Site', 1, true);
    await a.page.getByRole('button', { name: 'View more options' }).first().click();
    await a.page.waitForTimeout(800);
    await a.page.getByText('Publish with descendants', { exact: true }).first().click();
    await a.page.waitForTimeout(1500);
    await a.page.screenshot({ path: `${out}/${step}-A-1-publish-dialog.png` });
    await a.page.locator('uui-modal-dialog uui-button[look="primary"], uui-dialog uui-button[look="primary"], umb-modal uui-button[look="primary"]').last().click();
    const t0 = Date.now();
    log(`editor A confirmed "Publish with descendants" on "${a.target.name}"`);
    record({ editor: 'A', label: 'publish-with-descendants-confirmed', page: a.target.name });
    await a.page.waitForTimeout(1500);
    fs.writeFileSync(`${out}/a-saved`, new Date().toISOString());
    await save(b, 'during-publish');
    // Wait for A's publish to finish (the back office shows a notification), then B saves again.
    await a.page.locator('uui-toast-notification').first().waitFor({ timeout: 300000 }).catch(() => {});
    await a.page.waitForTimeout(Math.max(3000, 20000 - (Date.now() - t0)));
    await a.page.screenshot({ path: `${out}/${step}-A-2-after-publish.png` });
    await save(b, 'after-publish');
  } else if (step === 'control') {
    await save(await openEditor(browser, 'B', 'WriteLockLookKit Other Site', 1, true), 'no-publish-running');
  } else {
    throw new Error(`unknown STEP ${step}`);
  }
  await browser.close();
})().catch((e) => { console.error(`[${step}] FAILED`, e.message); record({ error: e.message }); process.exit(1); });
