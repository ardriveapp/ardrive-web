// Runs real apps through the private app loader and, side by side, served plainly.
// Everything is local: the stand-in gateway, a plain static server, and any
// request that would leave this machine is aborted (and counted) in both modes.
//
//   node tool/private_app/real_apps_e2e.mjs <chromium|firefox> <fixtureDir> <resultsDir> <apps.json> [onlyApp]
//
// apps.json: [{ name, dir, mode: spa|mpa, home, deep: [paths], ready?: ms, kind? }]
// Env: PA_PORT (gateway, default 8200), PA_PLAIN_PORT (first plain server port, default 8210),
//      PA_PLAYWRIGHT, PA_CHROMIUM, PA_FIREFOX.
// Writes <resultsDir>/<browser>/<app>/result.json and screenshots, and prints a summary.

import { spawn } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import { createRequire } from 'node:module';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const home = os.homedir();
const pw = (() => {
  for (const d of [process.env.PA_PLAYWRIGHT, path.join(home, 'src/ardrive-web/tool/web_e2e/node_modules')].filter(Boolean)) {
    try { return createRequire(path.join(d, 'x.js'))('playwright-core'); } catch (e) { /* next */ }
  }
  throw new Error('playwright-core not found; set PA_PLAYWRIGHT');
})();

const [browserName, fixtureArg, resultsArg, appsArg, only] = process.argv.slice(2);
const FIX = path.resolve(fixtureArg);
const RES = path.resolve(resultsArg);
const apps = JSON.parse(fs.readFileSync(appsArg, 'utf8')).filter((a) => !only || a.name === only);
const PORT = Number(process.env.PA_PORT || 8200);
const PLAIN0 = Number(process.env.PA_PLAIN_PORT || 8210);
for (const p of [PORT, PLAIN0, PLAIN0 + apps.length]) if (p < 8200 || p > 8399) throw new Error('use ports 8200-8399');
const keys = JSON.parse(fs.readFileSync(path.join(FIX, 'keys.json'), 'utf8'));
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
// A monotonic clock: the wall clock jumps on this machine.
const Date_now = () => Number(process.hrtime.bigint() / 1000000n);
const SCHEME = process.env.PA_TLS ? 'https' : 'http';
if (process.env.PA_TLS) process.env.NODE_TLS_REJECT_UNAUTHORIZED = '0';
const CTL = `${SCHEME}://localhost:${PORT}/_ctl`;
const ctl = (q) => fetch(`${CTL}/set?` + q);
let gathered = [];
// The gateway clears its log when read; keep what was read so nothing is lost between steps.
const hitsNow = async () => { const h = await (await fetch(`${CTL}/hits`)).json(); gathered.push(...h); return h; };

const procs = [];
const gw = spawn(process.execPath, [path.join(here, 'gateway.mjs'), FIX, String(PORT)], { stdio: ['ignore', 'inherit', 'inherit'] });
procs.push(gw);
apps.forEach((a, i) => {
  a.plainPort = PLAIN0 + i;
  procs.push(spawn(process.execPath, [path.join(here, 'plain_server.mjs'), path.resolve(a.dir), String(a.plainPort), ...(a.mode === 'spa' ? ['--spa'] : [])], { stdio: ['ignore', 'inherit', 'inherit'] }));
});
console.log('pids', procs.map((p) => p.pid).join(' '));
const cleanup = () => { for (const p of procs) try { p.kill('SIGTERM'); } catch (e) { /* gone */ } };
process.on('exit', cleanup);
process.on('SIGINT', () => process.exit(1));
await sleep(1500);

const exe = browserName === 'firefox'
  ? process.env.PA_FIREFOX || (() => { const d = path.join(home, '.cache/ms-playwright'); const f = fs.readdirSync(d).filter((x) => x.startsWith('firefox-')).sort().pop(); return path.join(d, f, 'firefox/firefox'); })()
  : process.env.PA_CHROMIUM || path.join(home, '.cache/ms-playwright/chromium-1254/chrome-linux-arm64/chrome');
const launch = () => (browserName === 'firefox' ? pw.firefox : pw.chromium).launch({ executablePath: exe, headless: true,
  // A dead proxy for everything but localhost: page.route does not see requests from a page a service worker controls
  // (Firefox), so the proxy is what keeps a real app's analytics and price calls from leaving this machine.
  ...(browserName === 'firefox' ? { firefoxUserPrefs: { 'network.proxy.type': 1, 'network.proxy.http': '127.0.0.1', 'network.proxy.http_port': 1, 'network.proxy.ssl': '127.0.0.1', 'network.proxy.ssl_port': 1, 'network.proxy.no_proxies_on': 'localhost, 127.0.0.1, .localhost', 'network.proxy.allow_hijacking_localhost': false } }
    : { args: ['--no-sandbox', '--ignore-certificate-errors', '--proxy-server=http://127.0.0.1:1', '--proxy-bypass-list=*.localhost;localhost;127.0.0.1'] }) });

// ---- page instrumentation ----
const isLocal = (u) => /^https?:\/\/([a-z0-9.-]+\.)?localhost(:\d+)?\//.test(u) || /^(data|blob|about):/.test(u);
const norm = (u) => u.replace(/^https?:\/\/[^/]+/, '').replace(/#.*/, '').replace(/[?&]k=[A-Za-z0-9_-]{43}/, '');
function instrument(ctx, rec) {
  ctx.route((u) => !isLocal(u.href), (r) => { rec.external.add(r.request().method() + ' ' + new URL(r.request().url()).origin + new URL(r.request().url()).pathname); return r.abort('blockedbyclient'); });
  const hook = (page) => {
    page.on('console', (m) => { if (m.type() === 'error') rec.console.push((m.location().url ? '[' + norm(m.location().url).slice(0, 60) + '] ' : '') + m.text().replace(/\((Not Found|)\)/, '').slice(0, 300)); });
    page.on('pageerror', (e) => rec.pageerrors.push(String(e.message || e).slice(0, 300)));
    page.on('requestfailed', (r) => { if (isLocal(r.url())) rec.failed.add(norm(r.url()) + ' ' + (r.failure()?.errorText || '')); else rec.external.add(r.method() + ' ' + new URL(r.url()).origin + new URL(r.url()).pathname); });
    page.on('response', (r) => { if (isLocal(r.url()) && r.status() >= 400) rec.failed.add(norm(r.url()) + ' ' + r.status()); });
    page.on('request', (r) => rec.requests++);
  };
  ctx.on('page', hook);
  return hook;
}
const newRec = () => ({ console: [], pageerrors: [], failed: new Set(), external: new Set(), requests: 0 });
const flat = (rec) => ({ console: [...new Set(rec.console)], pageerrors: [...new Set(rec.pageerrors)], failed: [...rec.failed].sort(), external: [...rec.external].sort(), requests: rec.requests });

const appState = (page) => page.evaluate(() => ({ pa: document.documentElement.dataset.paState || '', ctl: !!(navigator.serviceWorker && navigator.serviceWorker.controller), ready: document.readyState })).catch(() => ({ pa: 'x', ctl: false, ready: '' }));
async function waitApp(page, ms = 90000) {
  const t = Date_now();
  while (Date_now() - t < ms) {
    const s = await appState(page);
    if (!s.pa && s.ready === 'complete') return true;
    await sleep(100);
  }
  return false;
}
async function waitState(page, want, ms = 60000) {
  const t = Date_now();
  while (Date_now() - t < ms) {
    const s = await appState(page);
    if (want.includes(s.pa)) return s.pa;
    await sleep(100);
  }
  return 'timeout';
}
/** What a page shows: title, visible text hash and length, counts. Compared plain vs private. */
const snap = (page) => page.evaluate(() => {
  const t = (document.body ? document.body.innerText : '').replace(/\s+/g, ' ').trim();
  return { title: document.title, path: location.pathname + location.hash.replace(/k=[A-Za-z0-9_-]{43}/, 'k=…'), textLen: t.length, text: t.slice(0, 160), imgs: document.images.length, imgsOk: [...document.images].filter((i) => i.complete && i.naturalWidth > 0).length, links: document.links.length, sheets: document.styleSheets.length, flutter: !!document.querySelector('flt-glass-pane'), h: document.documentElement.scrollHeight };
}).catch((e) => ({ error: String(e.message).slice(0, 100) }));
const textHash = (page) => page.evaluate(() => { const t = (document.body ? document.body.innerText : '').replace(/\s+/g, ' ').trim(); let h = 5381; for (let i = 0; i < t.length; i++) h = ((h * 33) ^ t.charCodeAt(i)) >>> 0; return h.toString(16); }).catch(() => '');
const settleIdle = async (page, quiet = 800, max = 20000) => {
  let last = Date_now();
  const on = () => { last = Date_now(); };
  page.on('request', on);
  const t = Date_now();
  while (Date_now() - last < quiet && Date_now() - t < max) await sleep(100);
  page.off('request', on);
};

// ---- the run ----
const out = {};
const browser = await launch();
for (const a of apps) {
  const base = path.join(RES, browserName, a.name);
  fs.mkdirSync(base, { recursive: true });
  const k = keys[a.name];
  const PLAIN = `${SCHEME}://plain-${a.name}.localhost:${a.plainPort}`;
  const SITE = `${SCHEME}://${a.name}.gw.localhost:${PORT}`;
  const R = { app: a.name, browser: browserName, notes: [] };
  const step = async (label, fn) => { try { return await fn(); } catch (e) { R[label + '_error'] = String(e.stack || e.message).split('\n').slice(0, 3).join(' | '); console.log('  !!', a.name, label, R[label + '_error']); } };
  console.log('==', browserName, a.name);

  // 1. plain
  await step('plain', async () => {
    const ctx = await browser.newContext({ ignoreHTTPSErrors: true, viewport: { width: 1280, height: 800 } });
    const rec = newRec(); const hook = instrument(ctx, rec);
    const page = await ctx.newPage();
    const t = Date_now();
    await page.goto(PLAIN + a.home, { waitUntil: 'load', timeout: 60000 });
    R.plainLoadMs = Date_now() - t;
    await settleIdle(page); await sleep(a.ready || 1500);
    R.plainSettledMs = Date_now() - t;
    R.plainSnap = await snap(page); R.plainHash = await textHash(page);
    await page.screenshot({ path: path.join(base, 'plain.png') });
    R.plainDeep = [];
    for (const d of a.deep || []) {
      const p2 = await ctx.newPage();
      const r = await p2.goto(PLAIN + d, { waitUntil: 'load', timeout: 60000 }).catch((e) => null);
      await settleIdle(p2); await sleep(a.ready ? Math.min(a.ready, 2500) : 800);
      R.plainDeep.push({ path: d, status: r && r.status(), snap: await snap(p2), hash: await textHash(p2) });
      await p2.screenshot({ path: path.join(base, 'plain-deep-' + R.plainDeep.length + '.png') });
      await p2.close();
    }
    R.plainRec = flat(rec);
    await ctx.close();
  });

  // 2. private, by password; then by link
  for (const via of ['password', 'link']) {
    await step(via, async () => {
      await hitsNow(); gathered = [];
      const ctx = await browser.newContext({ ignoreHTTPSErrors: true, viewport: { width: 1280, height: 800 } });
      const rec = newRec(); const hook = instrument(ctx, rec);
      const page = await ctx.newPage();
      const P = { via };
      const t0 = Date_now();
      await page.goto(SITE + a.home + (via === 'link' ? '#k=' + k.publicationKey : ''), { waitUntil: 'load', timeout: 60000 });
      const st = await waitState(page, via === 'link' ? ['link'] : ['password', 'new-password', 'link']);
      P.unlockPageMs = Date_now() - t0; P.unlockState = st;
      if (st === 'timeout' || (st === 'unsupported')) { P.fail = 'unlock page state ' + st + ' ' + (await page.evaluate(() => document.documentElement.dataset.paReason || '').catch(() => '')); R[via] = P; await ctx.close(); return; }
      if (via === 'password') await page.fill('#pa-password', k.password);
      if (await page.isVisible('#pa-remember').catch(() => false)) await page.setChecked('#pa-remember', true);
      if (via === 'password') await page.screenshot({ path: path.join(base, 'unlock.png') });
      const t1 = Date_now();
      await page.click('#pa-submit');
      const ok = await waitApp(page, 120000);
      P.unlockToAppMs = Date_now() - t1; P.firstLoadTotalMs = Date_now() - t0; P.opened = ok;
      if (!ok) { P.fail = 'did not open: ' + JSON.stringify(await appState(page)) + ' ' + (await page.evaluate(() => document.getElementById('pa-message')?.textContent).catch(() => '')); await page.screenshot({ path: path.join(base, via + '-fail.png') }); R[via] = P; P.rec = flat(rec); await ctx.close(); return; }
      await settleIdle(page); await sleep(a.ready || 1500);
      P.settledMs = Date_now() - t0;
      P.snap = await snap(page); P.hash = await textHash(page);
      P.urlAfter = page.url().replace(/k=[A-Za-z0-9_-]{43}/, 'k=…');
      P.keyInAddress = /k=[A-Za-z0-9_-]{43}/.test(page.url());
      await page.screenshot({ path: path.join(base, via === 'password' ? 'private.png' : 'private-link.png') });
      P.externalCanary = await page.evaluate(() => fetch('https://example.com/', { mode: 'no-cors' }).then(() => 'REACHED THE INTERNET', () => 'blocked')).catch((e) => 'err');
      P.sw = await page.evaluate(async () => { const r = await navigator.serviceWorker.getRegistrations(); return r.map((x) => x.scope.replace(/^https?:\/\/[^/]+/, '')); }).catch(() => null);

      // reload
      const tr = Date_now();
      await page.reload({ waitUntil: 'load', timeout: 60000 });
      P.reloadOpen = await waitApp(page, 60000); await settleIdle(page); await sleep(a.ready ? Math.min(a.ready, 2500) : 800);
      P.reloadMs = Date_now() - tr; P.reloadSnap = await snap(page); P.reloadHash = await textHash(page);

      // deep links (navigations in the unlocked origin), compared with plain
      P.deep = [];
      for (const [i, d] of (a.deep || []).entries()) {
        const p2 = await ctx.newPage();
        const td = Date_now();
        const r = await p2.goto(SITE + d, { waitUntil: 'load', timeout: 60000 }).catch(() => null);
        const open = await waitApp(p2, 60000); await settleIdle(p2); await sleep(a.ready ? Math.min(a.ready, 2500) : 800);
        P.deep.push({ path: d, status: r && r.status(), open, ms: Date_now() - td, snap: await snap(p2), hash: await textHash(p2) });
        await p2.screenshot({ path: path.join(base, `private-deep-${i + 1}${via === 'link' ? '-link' : ''}.png`) });
        await p2.close();
      }

      // a second tab, same origin, no unlock
      if (via === 'password') {
        const p3 = await ctx.newPage();
        await p3.goto(SITE + a.home, { waitUntil: 'load', timeout: 60000 });
        P.secondTabOpen = await waitApp(p3, 30000); await settleIdle(p3); await sleep(800);
        P.secondTabHash = await textHash(p3);
        await p3.close();

        // media seek: any <video> or <audio> the app has on the page configured by the app entry
        if (a.media) {
          const pm = await ctx.newPage();
          await pm.goto(SITE + a.media, { waitUntil: 'load' });
          await waitApp(pm, 30000); await sleep(1200);
          await hitsNow();
          P.media = await pm.evaluate(async () => {
            const v = document.querySelector('video,audio');
            if (!v) return { none: true };
            await new Promise((res) => { if (v.readyState >= 1) res(); else v.onloadedmetadata = res; setTimeout(res, 8000); });
            const dur = v.duration;
            const seek = (to) => new Promise((res) => { const t = setTimeout(() => res(false), 8000); v.onseeked = () => { clearTimeout(t); res(true); }; v.currentTime = to; });
            const a1 = await seek(dur * 0.8); const pos1 = v.currentTime;
            const a2 = await seek(dur * 0.2); const pos2 = v.currentTime;
            let played = false; try { v.muted = true; await v.play(); await new Promise((r) => setTimeout(r, 700)); played = v.currentTime > pos2; v.pause(); } catch (e) { played = 'ERR ' + e.name; }
            return { dur, seekedLate: a1, pos1, seekedEarly: a2, pos2, played, readyState: v.readyState, err: v.error ? v.error.code : null };
          });
          P.mediaGatewayRanges = (await hitsNow()).filter((h) => h.raw).map((h) => h.range || 'full');
          await pm.close();
        }

        // offline: the gateway's data route is down; the app's own origin still answers the loader's files
        await hitsNow();
        await ctl('down=1');
        const pOff = await ctx.newPage();
        const to = Date_now();
        const ro = await pOff.goto(SITE + a.home, { waitUntil: 'load', timeout: 45000 }).catch((e) => null);
        P.offlineOpen = await waitApp(pOff, 30000); await settleIdle(pOff); await sleep(1200);
        P.offlineSnap = await snap(pOff); P.offlineHash = await textHash(pOff); P.offlineMs = Date_now() - to;
        P.offlineState = await appState(pOff);
        await pOff.screenshot({ path: path.join(base, 'offline.png') });
        await pOff.close();
        await ctl('down=0');
        // fully offline: the browser has no network at all (the gateway is not asked)
        await hitsNow();
        await ctx.setOffline(true);
        const pHard = await ctx.newPage();
        await pHard.goto(SITE + a.home, { waitUntil: 'load', timeout: 30000 }).catch((e) => null);
        P.hardOfflineOpen = await waitApp(pHard, 20000); await sleep(1200);
        P.hardOfflineHash = await textHash(pHard);
        await pHard.screenshot({ path: path.join(base, 'offline-hard.png') });
        await pHard.close();
        await ctx.setOffline(false);
      }
      P.rec = flat(rec);
      // what reached the gateway beyond the loader's own files, and from the data route
      await hitsNow();
      const hits = gathered;
      P.gatewaySite = [...new Set(hits.filter((h) => h.site).map((h) => h.path))];
      P.gatewayRawCount = hits.filter((h) => h.raw).length;
      R[via] = P;
      await ctx.close();
    });
  }

  // 3. side by side
  await step('sbs', async () => {
    const f = (n) => (fs.existsSync(path.join(base, n)) ? 'data:image/png;base64,' + fs.readFileSync(path.join(base, n)).toString('base64') : '');
    const ctx = await browser.newContext({ ignoreHTTPSErrors: true, viewport: { width: 2580, height: 860 } });
    const page = await ctx.newPage();
    await page.setContent(`<body style="margin:0;background:#222;color:#fff;font:14px sans-serif"><div style="display:flex;gap:20px;padding:10px"><div><div>plain (${browserName})</div><img src="${f('plain.png')}" width="1260"></div><div><div>private (${browserName})</div><img src="${f('private.png')}" width="1260"></div></div></body>`);
    await page.waitForTimeout(500);
    await page.screenshot({ path: path.join(base, 'side-by-side.png') });
    await ctx.close();
  });
  fs.writeFileSync(path.join(base, 'result.json'), JSON.stringify(R, null, 1));
  out[a.name] = R;
}
await browser.close();
cleanup();
console.log('done');
process.exit(0);
