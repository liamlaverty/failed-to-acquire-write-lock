// WriteLockLookKit reader probes: what other readers experience while a writer holds or waits for the content lock.
//   - Back-office reads, as editor C: the content tree's children and a document (GET), about once a second. These are
//     the Management API calls the back office makes; a document that is not in the repository cache takes the
//     ContentTree read lock, so it queues behind a waiting writer.
//   - Public reads: the Delivery API (GET /umbraco/delivery/api/v2/content/item/{id}), about every 250 ms: one warm
//     page, pages never requested before ("cold") outside the changed branch, and cold pages inside it.
// Requests start on a fixed schedule and are not awaited before the next one starts, so a stalled request shows its
// full latency without delaying the samples after it. Each result is one line in $OUT/probes.jsonl; summarise()
// writes $OUT/readers.md (before the window, during it, and after it).
const fs = require('fs');

function startProbes({ out, step, url, bo, front, warmId, coldOutside, coldInside, boTreeParentId, boDocIds }) {
  const file = `${out}/probes.jsonl`;
  const rec = (o) => fs.appendFileSync(file, JSON.stringify({ step, t: Date.now(), ...o }) + '\n');
  const timers = [];
  let inflight = 0;
  const fire = (kind, fn) => {
    if (inflight > 40) { rec({ kind, skipped: 'too many in flight' }); return; }
    inflight++;
    const t0 = Date.now();
    fn().then((r) => rec({ kind, ms: Date.now() - t0, status: r.status() }))
      .catch((e) => rec({ kind, ms: Date.now() - t0, status: 'error', error: String(e.message).slice(0, 160) }))
      .finally(() => { inflight--; });
  };
  const deliver = (id) => () => front.get(`${url}/umbraco/delivery/api/v2/content/item/${id}`, { timeout: 120000 });
  const manage = (path) => () => bo.get(`${url}/umbraco/management/api/v1/${path}`, { headers: { Authorization: 'Bearer [redacted]' }, timeout: 120000 });
  let outsideIndex = 0, insideIndex = 0, boIndex = 0, tick = 0;
  timers.push(setInterval(() => {
    tick++;
    if (tick % 2 === 0) { fire('public-warm', deliver(warmId)); }
    else if (tick % 4 === 1 && outsideIndex < coldOutside.length) { fire('public-cold-outside', deliver(coldOutside[outsideIndex++])); }
    else if (insideIndex < coldInside.length) { fire('public-cold-inside', deliver(coldInside[insideIndex++])); }
  }, 250));
  timers.push(setInterval(() => {
    fire('backoffice-tree', manage(`tree/document/children?parentId=${boTreeParentId}&skip=0&take=20`));
    if (boIndex < boDocIds.length) { fire('backoffice-document', manage(`document/${boDocIds[boIndex++]}`)); }
  }, 1000));
  return {
    mark: (label) => rec({ mark: label }),
    stop: async () => { timers.forEach(clearInterval); for (let i = 0; i < 240 && inflight > 0; i++) { await new Promise((r) => setTimeout(r, 500)); } },
  };
}

function summarise(out) {
  const lines = fs.existsSync(`${out}/probes.jsonl`) ? fs.readFileSync(`${out}/probes.jsonl`, 'utf8').trim().split('\n').map((l) => JSON.parse(l)) : [];
  const start = lines.find((l) => l.mark === 'window-start')?.t;
  const end = lines.find((l) => l.mark === 'window-end')?.t;
  const phase = (l) => (start && l.t < start ? 'before' : end && l.t - l.ms > end ? 'after' : 'during');
  const kinds = ['public-warm', 'public-cold-outside', 'public-cold-inside', 'backoffice-tree', 'backoffice-document'];
  const pct = (a, p) => (a.length ? a[Math.min(a.length - 1, Math.floor(p * a.length))] : null);
  const rows = ['| Reader | Phase | Requests | p50 ms | p95 ms | max ms | Errors or non-200 |', '|---|---|---|---|---|---|---|'];
  for (const k of kinds) {
    for (const ph of ['before', 'during', 'after']) {
      const s = lines.filter((l) => l.kind === k && l.ms !== undefined && phase(l) === ph);
      if (!s.length) { continue; }
      const ms = s.map((l) => l.ms).sort((a, b) => a - b);
      const bad = s.filter((l) => l.status !== 200).length;
      rows.push(`| ${k} | ${ph} | ${s.length} | ${pct(ms, 0.5)} | ${pct(ms, 0.95)} | ${ms[ms.length - 1]} | ${bad} |`);
    }
  }
  const window = start && end ? `The window runs from editor A's confirmation until A's operation had finished (${((end - start) / 1000).toFixed(1)} s). A request counts as "during" if it was in flight at any point inside the window.` : 'The window marks were not recorded.';
  fs.writeFileSync(`${out}/readers.md`, `${window}\n\n${rows.join('\n')}\n`);
}

module.exports = { startProbes, summarise };
