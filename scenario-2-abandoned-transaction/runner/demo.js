// WriteLockLookKit, scenario 2 runner: two editors in the back office, driven with Playwright.
// Env: SITE_URL, ADMIN_EMAIL, ADMIN_PASSWORD, EDITOR_B_EMAIL, EDITOR_B_PASSWORD (never printed), STEP, OUT (default /out).
//   STEP=pair     editors A (admin) and B (Editors group) open and edit a page each, then A saves and B saves straight
//                 after. A's page is under "WriteLockLookKit Demo Site", B's is "Another editor's page" in
//                 "WriteLockLookKit Other Site". Writes $OUT/a-saved between the two saves.
//   STEP=b-again  editor B saves again (run.sh does this after killing the blocking session).
// Each step writes screenshots and appends one JSON line per save to $OUT/steps.jsonl.
const { chromium } = require('playwright');
const fs = require('fs');

const url = process.env.SITE_URL;
const out = process.env.OUT || '/out';
const step = process.env.STEP || 'pair';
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

async function openEditor(browser, who, rootName, depth) {
  const context = await browser.newContext({ viewport: { width: 1400, height: 900 } });
  const page = await context.newPage();
  const saves = [];
  page.on('response', async (r) => {
    if (r.request().method() === 'PUT' && /\/management\/api\/v1\/document\/[0-9a-f-]+$/.test(r.url())) {
      let body = '';
      try { body = (await r.text()).slice(0, 400); } catch { /* ignore */ }
      saves.push({ status: r.status(), body });
    }
  });
  if (who === 'A') { await login(page, process.env.ADMIN_EMAIL, process.env.ADMIN_PASSWORD); }
  else { await login(page, process.env.EDITOR_B_EMAIL, process.env.EDITOR_B_PASSWORD); }
  const target = await findNode(page, rootName, depth);
  await page.goto(`${url}/umbraco/section/content/workspace/document/edit/${target.id}`, { waitUntil: 'networkidle', timeout: 60000 });
  await page.waitForTimeout(1500);
  await page.locator('umb-property:has-text("Title") input, [alias="title"] input').first()
    .fill(`Edited by editor ${who} at ${new Date().toISOString().slice(11, 19)}`);
  await page.screenshot({ path: `${out}/${step}-${who}-1-edited.png` });
  log(`editor ${who} has "${target.name}" open and edited`);
  return { who, page, saves, target };
}

async function save(ed) {
  const before = ed.saves.length;
  const t0 = Date.now();
  await ed.page.getByRole('button', { name: 'Save', exact: true }).first().click();
  for (let i = 0; i < 120 && ed.saves.length === before; i++) { await ed.page.waitForTimeout(250); }
  await ed.page.waitForTimeout(1500);
  const ms = Date.now() - t0;
  const res = ed.saves[before] || { status: 'no response within 30 s' };
  const toasts = (await ed.page.locator('uui-toast-notification').allInnerTexts().catch(() => [])).map(t => t.replace(/\s+/g, ' ').slice(0, 300));
  await ed.page.screenshot({ path: `${out}/${step}-${ed.who}-2-after-save.png` });
  log(`editor ${ed.who} saved "${ed.target.name}": HTTP ${res.status} after ${ms} ms`);
  record({ editor: ed.who, page: ed.target.name, saveStatus: res.status, elapsedMs: ms, notifications: toasts });
}

(async () => {
  const browser = await chromium.launch();
  if (step === 'pair') {
    const a = await openEditor(browser, 'A', 'WriteLockLookKit Demo Site', 2);
    const b = await openEditor(browser, 'B', 'WriteLockLookKit Other Site', 1);
    await save(a);
    fs.writeFileSync(`${out}/a-saved`, new Date().toISOString());
    await save(b);
  } else if (step === 'b-again') {
    await save(await openEditor(browser, 'B', 'WriteLockLookKit Other Site', 1));
  } else {
    throw new Error(`unknown STEP ${step}`);
  }
  await browser.close();
})().catch((e) => { console.error(`[${step}] FAILED`, e.message); record({ error: e.message }); process.exit(1); });
