// WriteLockLookKit, scenario 5 runner: one editor saving through a server's start-up work, driven with Playwright.
// Env: SITE_URL, EDITOR_B_EMAIL, EDITOR_B_PASSWORD (never printed), DURATION_S (default 240), OUT (default /out), STEP.
//   STEP=saves  editor B (Editors group) signs in to SITE_URL, opens "Another editor's page" in "WriteLockLookKit Other
//               Site", writes $OUT/b-ready, then edits and saves it about every 0.5 s for DURATION_S seconds, while run.sh
//               restarts, redeploys or starts a server. Each save appends one JSON line to $OUT/steps.jsonl.
const { chromium } = require('playwright');
const fs = require('fs');

const url = process.env.SITE_URL;
const out = process.env.OUT || '/out';
const step = process.env.STEP || 'saves';
const record = (o) => fs.appendFileSync(`${out}/steps.jsonl`, JSON.stringify({ step, at: new Date().toISOString(), ...o }) + '\n');
const log = (...a) => console.log(`[${step}]`, ...a);

async function login(page, email, password) {
  await page.goto(`${url}/umbraco`, { waitUntil: 'networkidle', timeout: 120000 });
  await page.locator('input[name="username"]').first().fill(email);
  const pass = page.locator('input[name="password"]').first();
  await pass.fill(password);
  await pass.press('Enter');
  await page.waitForURL(/section\/content/, { timeout: 120000 });
}

async function api(page, path) {
  // Umbraco 17 keeps the access token in an HTTP-only cookie; the back office sends a placeholder bearer token.
  const r = await page.request.get(`${url}/umbraco/management/api/v1/${path}`, { headers: { Authorization: 'Bearer [redacted]' } });
  if (!r.ok()) { throw new Error(`GET ${path} -> ${r.status()}`); }
  return r.json();
}

(async () => {
  if (step !== 'saves') { throw new Error(`unknown STEP ${step}`); }
  const browser = await chromium.launch();
  const page = await (await browser.newContext({ viewport: { width: 1400, height: 900 } })).newPage();
  const saves = [];
  page.on('response', (r) => {
    if (r.request().method() === 'PUT' && /\/management\/api\/v1\/document\/[0-9a-f-]+$/.test(r.url())) { saves.push({ status: r.status() }); }
  });
  await login(page, process.env.EDITOR_B_EMAIL, process.env.EDITOR_B_PASSWORD);
  const roots = await api(page, 'tree/document/root?skip=0&take=50');
  const other = roots.items.find(i => (i.variants?.[0]?.name || i.name) === 'WriteLockLookKit Other Site');
  const first = (await api(page, `tree/document/children?parentId=${other.id}&skip=0&take=1`)).items[0];
  const name = first.variants?.[0]?.name || first.name;
  await page.goto(`${url}/umbraco/section/content/workspace/document/edit/${first.id}`, { waitUntil: 'networkidle', timeout: 120000 });
  await page.waitForTimeout(1500);
  log(`editor B has "${name}" open on ${url}`);
  fs.writeFileSync(`${out}/b-ready`, new Date().toISOString());
  const until = Date.now() + 1000 * Number(process.env.DURATION_S || 240);
  let shot = false;
  for (let n = 1; Date.now() < until; n++) {
    await page.locator('umb-property:has-text("Title") input, [alias="title"] input').first()
      .fill(`Edited by editor B at ${new Date().toISOString().slice(11, 23)}`);
    const before = saves.length;
    const t0 = Date.now();
    await page.getByRole('button', { name: 'Save', exact: true }).first().click();
    for (let i = 0; i < 360 && saves.length === before; i++) { await page.waitForTimeout(250); }
    const ms = Date.now() - t0;
    const res = saves[before] || { status: 'no response within 90 s' };
    record({ editor: 'B', label: `save-${n}`, page: name, saveStatus: res.status, elapsedMs: ms });
    if (res.status !== 200) {
      log(`save ${n}: HTTP ${res.status} after ${ms} ms`);
      if (!shot) { await page.waitForTimeout(800); await page.screenshot({ path: `${out}/${step}-B-first-failure.png` }); shot = true; }
    }
    await page.waitForTimeout(500);
  }
  const all = fs.readFileSync(`${out}/steps.jsonl`, 'utf8').trim().split('\n').map(l => JSON.parse(l));
  log(`editor B made ${all.length} saves: ${all.filter(s => s.saveStatus === 200).length} succeeded, ${all.filter(s => s.saveStatus === 500).length} failed`);
  await browser.close();
})().catch((e) => { console.error(`[${step}] FAILED`, e.message); record({ error: e.message }); process.exit(1); });
