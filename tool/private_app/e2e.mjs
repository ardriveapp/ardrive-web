// The browser harness for the private app loader: builds the sealed fixtures,
// starts the stand-in gateway, and drives the unlock page, the service worker
// and the app in a real browser through Playwright.
//
//   node tool/private_app/e2e.mjs [chromium|firefox] [normal|private]
//
// Environment (all optional):
//   PA_PORT          the gateway's port (default 8200; use 8200-8399)
//   PA_WORK          where the fixture and results go (default ~/work/private-apps)
//   PA_PLAYWRIGHT    path to a node_modules containing playwright-core
//   PA_CHROMIUM / PA_FIREFOX   browser executables (default: the Playwright cache)
//   PA_CLIP          a .webm for the video rows (rows are skipped without one)
//
// "private" is Firefox with private browsing forced on: the loader must say it
// cannot run there, not show a blank page.

import { spawn } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import { createRequire } from 'node:module';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { buildFixture, ramp } from './build_fixture.mjs';

const here = path.dirname(fileURLToPath(import.meta.url));
const repo = path.resolve(here, '../..');
const home = os.homedir();
const resolvePlaywright = () => {
  const candidates = [
    process.env.PA_PLAYWRIGHT,
    path.join(repo, 'tool/web_e2e/node_modules'),
    path.join(home, 'src/ardrive-web/tool/web_e2e/node_modules'),
  ].filter(Boolean);
  for (const dir of candidates) {
    try {
      return createRequire(path.join(dir, 'x.js'))('playwright-core');
    } catch (e) { /* next */ }
  }
  throw new Error('playwright-core not found; set PA_PLAYWRIGHT to a node_modules that has it');
};
const pw = resolvePlaywright();

const name = process.argv[2] || 'chromium';
const mode = process.argv[3] || 'normal';
const PORT = Number(process.env.PA_PORT || 8200);
if (PORT < 8200 || PORT > 8399) throw new Error('use ports 8200-8399');
const WORK = process.env.PA_WORK || path.join(home, 'work/private-apps');
const FIXTURE = path.join(WORK, `pa4b-fixture-${name}-${mode}`);
const APEX = `http://gw.localhost:${PORT}`;
const site = (label, p = '/') => `http://${label}.gw.localhost:${PORT}${p}`;
const clipPath = [process.env.PA_CLIP, path.join(home, 'work/private-apps-spike/app/media/clip.webm')].filter(Boolean).find((p) => fs.existsSync(p));

const WRONG = "That didn't open this app.";
const rows = [];
const row = (scenario, ok, detail = '') => {
  rows.push({ scenario, ok, detail });
  console.log((ok === true ? 'PASS' : ok === false ? 'FAIL' : 'NOTE') + '  ' + scenario + (detail ? '  - ' + detail : ''));
};
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const sha = (buf) => crypto.createHash('sha256').update(buf).digest('hex');

// ---- the page's state ----
const probe = async (page) => {
  try {
    return await page.evaluate(() => {
      if (window.__done) return 'app';
      const s = document.documentElement.dataset.paState;
      if (s === 'unsupported') return 'fail:' + document.documentElement.dataset.paReason;
      if (s === 'link') return 'link';
      if (s === 'broken') return 'broken';
      if (s === 'password' || s === 'linkonly' || s === 'new-password') return 'modal:' + document.getElementById('pa-message').textContent;
      if (s === 'network') return 'network';
      return '';
    });
  } catch (e) {
    return '';
  }
};
const settle = async (page, { not, ms = 25000 } = {}) => {
  const t = performance.now();
  while (performance.now() - t < ms) {
    const s = await probe(page);
    if (s && s !== not) return s;
    await sleep(100);
  }
  return 'timeout';
};
const unlock = async (page, password, remember = true) => {
  await page.fill('#pa-password', password);
  if (await page.isVisible('#pa-remember')) await page.setChecked('#pa-remember', remember);
  await page.click('#pa-submit');
  const t = performance.now();
  while (performance.now() - t < 30000) {
    const s = await probe(page);
    if (s === 'app' || s === 'broken' || s.startsWith('fail') || s === 'network' || (s.startsWith('modal:') && s.length > 6)) return s;
    await sleep(100);
  }
  return 'timeout';
};
// A link that carries the key shows the remember choice and one button.
const openLink = async (page, remember = true) => {
  let s = await settle(page);
  if (s === 'link') {
    await page.setChecked('#pa-remember', remember);
    await page.click('#pa-submit');
    s = await settle(page, { not: 'link' });
  }
  return s;
};
const report = (page) => page.evaluate(() => window.__report);
const good = (r, marker) => r && r.config === marker && r.lazy === 'lazy-chunk-ok' && r.img === 48 && r.css === 'rgb(12, 34, 56) true' && r.controlled === true;
const only = process.env.PA_ONLY ? new RegExp(process.env.PA_ONLY) : null; // PA_ONLY=T7 runs only the scenarios whose name matches
const guard = async (scenario, fn) => {
  if (only && !only.test(scenario)) return;
  try {
    await fn();
  } catch (e) {
    row(scenario, false, 'threw: ' + String(e.stack || e.message).split('\n').slice(0, 3).join(' | '));
  }
};
// Node cannot resolve *.localhost; the gateway answers its control routes on plain localhost too.
const CTL = `http://localhost:${PORT}/_ctl`;
const ctl = (q) => fetch(`${CTL}/set?` + q);
const point = (label, variant) => fetch(`${CTL}/point?label=${label}&variant=${variant}`);
const hitsNow = async () => (await fetch(`${CTL}/hits`)).json();
const fetchIn = async (page, url, init) => {
  // A page that is still navigating (the loader's own reload after an unlock) destroys the context under a read: ask again.
  for (let i = 0; ; i++) {
    try {
      return await fetchInOnce(page, url, init);
    } catch (e) {
      if (i >= 2 || !/Execution context was destroyed/.test(String(e && e.message))) throw e;
      await sleep(500);
    }
  }
};
const fetchInOnce = (page, url, init) =>
  page.evaluate(async ([u, i]) => {
    const r = await fetch(u, i || {});
    const b = new Uint8Array(await r.arrayBuffer());
    return { status: r.status, type: r.headers.get('content-type'), cr: r.headers.get('content-range'), ar: r.headers.get('accept-ranges'), serve: r.headers.get('x-private-app-serve'), ce: r.headers.get('content-encoding'), nosniff: r.headers.get('x-content-type-options'), csp: r.headers.get('content-security-policy'), bytes: Array.from(b) };
  }, [url, init]);
const buf = (r) => Buffer.from(r.bytes);
// A stand-in clipboard that records what the page copies (the real one needs permissions Firefox does not grant).
const STUB = "(() => { window.__copied = null; const w = (v) => { window.__copied = v; return Promise.resolve(); }; try { Object.defineProperty(navigator, 'clipboard', { value: { writeText: w, readText: () => Promise.resolve(window.__copied) }, configurable: true }); } catch (e) { /* the browser's own is kept */ } })();";

// ---- start the world ----
fs.mkdirSync(WORK, { recursive: true });
const keys = buildFixture(FIXTURE, { clip: clipPath });
const gw = spawn(process.execPath, [path.join(here, 'gateway.mjs'), FIXTURE, String(PORT)], { stdio: ['ignore', 'inherit', 'inherit'] });
const gwPid = gw.pid;
console.log('gateway pid', gwPid, '| clip', clipPath || 'none (video rows skipped)');
const stopGateway = () => {
  try { process.kill(gwPid); } catch (e) { /* already gone */ }
};
process.on('exit', stopGateway);
for (const sig of ['SIGINT', 'SIGTERM']) process.on(sig, () => { stopGateway(); process.exit(1); });
for (let i = 0; i < 50; i++) {
  try { await fetch(`${APEX}/ar-io/info`); break; } catch (e) { await sleep(100); }
}

const app = JSON.parse(fs.readFileSync(path.join(FIXTURE, 'keys.json')));

let browser;
let mkContext;
if (name === 'firefox') {
  const exec = process.env.PA_FIREFOX || path.join(home, '.cache/ms-playwright/firefox-1465/firefox/firefox');
  if (mode === 'private') {
    mkContext = async () => pw.firefox.launchPersistentContext(fs.mkdtempSync(path.join(WORK, 'pa4b-ffpriv-')), { headless: true, executablePath: exec, firefoxUserPrefs: { 'browser.privatebrowsing.autostart': true } });
  } else {
    browser = await pw.firefox.launch({ headless: true, executablePath: exec });
    mkContext = () => browser.newContext();
  }
} else {
  const exec = process.env.PA_CHROMIUM || path.join(home, '.cache/ms-playwright/chromium-1254/chrome-linux-arm64/chrome');
  browser = await pw.chromium.launch({ headless: true, executablePath: exec });
  mkContext = () => browser.newContext();
}
console.log('==', name, mode, browser ? browser.version() : '');

const SANDBOX = site('basic');

if (mode === 'private') {
  await guard('private window shows the regular-window screen', async () => {
    const ctx = await mkContext();
    const page = await ctx.newPage();
    await page.goto(SANDBOX);
    const s = await settle(page, { ms: 20000 });
    const text = await page.evaluate(() => document.getElementById('pa-heading').textContent);
    row('P1 private window: "Open this in a regular browser window", not a blank page', s.startsWith('fail:') && /regular browser window/.test(text), s + ' | ' + text);
    await ctx.close();
  });
  await finish();
}

// ---------------------------------------------------------------------------
await guard('1 first visit', async () => {
  const ctx = await mkContext();
  const page = await ctx.newPage();
  await page.goto(SANDBOX);
  let s = await settle(page);
  if (!s.startsWith('modal')) {
    row('1a first visit shows the unlock form', false, s);
    return ctx.close();
  }
  row('1a first visit shows the unlock form', true);
  row('1a2 the page title comes from publication.json', (await page.title()) === 'Secret app', await page.title());
  row('1b wrong password is refused with the page\'s words', (await unlock(page, 'nope')) === 'modal:' + WRONG);
  const swErrors = [];
  page.on('console', (m) => { if (/ServiceWorker intercepted|NS_ERROR_/.test(m.text())) swErrors.push(m.text().slice(0, 140)); });
  const t0 = performance.now();
  s = await unlock(page, keys.basic.password);
  const r = s === 'app' ? await report(page) : null;
  row('1c right password (Argon2id m=64 MiB, t=3) runs the app (css, image, lazy import, fetch)', s === 'app' && good(r, 'v1'), s === 'app' ? `${performance.now() - t0} ms; ` + JSON.stringify(r) : s);
  if (s !== 'app') return ctx.close();
  row('1d the key left the address bar', !page.url().includes('k='));
  row('1e audio: metadata + seek to 80% (AES256-CTR, real layout)', /^dur 60\.0 seeked 48\.0/.test(r.audio), String(r.audio));
  row('1e2 audio in a GCM file: metadata + seek (streamed)', /^dur 34\.0 seeked 27\.2/.test(r.audio2), String(r.audio2));
  if (clipPath) row('1e3 video: metadata + seek to 80%', /^dur \d+\.\d seeked \d+\.\d/.test(r.video) && Number(/seeked ([\d.]+)/.exec(r.video)[1]) > 0.7 * Number(/dur ([\d.]+)/.exec(r.video)[1]), String(r.video));
  else row('1e3 video seek', null, 'skipped: no clip.webm (set PA_CLIP)');
  if (clipPath) {
    // Seeks that replace each other: ranges aborted half way, and the worker must not call that an error.
    await page.evaluate(async () => {
      const v = document.getElementById('vid');
      for (const f of [0.2, 0.9, 0.4, 0.8, 0.1, 0.7, 0.3]) { v.currentTime = v.duration * f; await new Promise((r) => setTimeout(r, 90)); }
    });
    await sleep(1200);
    row('1e3b quick seeks that abort and replace each other leave no "ServiceWorker intercepted the request" error in the console' + (name === 'firefox' ? ' (Firefox logs one when its media cache cancels an intercepted request, NS_ERROR_PARSED_DATA_CACHED, even for a response served whole: noted, not failed)' : ''), name === 'firefox' ? null : swErrors.length === 0, `${swErrors.length} logged`);
  }
  const ico = await fetchIn(page, '/favicon.ico');
  row('1e3c an icon the app does not have is answered empty (204), not a 404', ico.status === 204, String(ico.status));
  const media = ['media/big.wav', 'media/long.wav', ...(clipPath ? ['media/clip.webm'] : [])];
  const whole = await page.evaluate(async (fs) => {
    const out = {};
    for (const f of fs) {
      const b = await (await fetch(f)).arrayBuffer();
      out[f] = Array.from(new Uint8Array(await crypto.subtle.digest('SHA-256', b))).map((x) => x.toString(16).padStart(2, '0')).join('');
    }
    return out;
  }, media);
  const want = { 'media/long.wav': sha(buildWav(60)), 'media/big.wav': sha(buildWav(34)), 'media/clip.webm': clipPath ? sha(fs.readFileSync(clipPath)) : null };
  row('1e4 whole streamed files match the originals byte for byte', media.every((f) => whole[f] === want[f]), media.map((f) => f + ':' + (whole[f] === want[f])).join(' '));
  const longWav = buildWav(60);
  const OFF = 3000001;
  const g = await fetchIn(page, 'media/long.wav', { headers: { Range: `bytes=${OFF}-${OFF + 99}` } });
  row('1f byte range from the middle of a CTR file is exact', g.status === 206 && buf(g).equals(longWav.subarray(OFF, OFF + 100)) && g.serve === 'stream', `${g.status} ${g.cr} ${g.serve}`);
  const bigWav = buildWav(34);
  const g1 = await fetchIn(page, 'media/big.wav', { headers: { Range: 'bytes=1000003-1000102' } });
  row('1e5 byte range from the middle of a streamed GCM file is exact', g1.status === 206 && buf(g1).equals(bigWav.subarray(1000003, 1000103)) && g1.serve === 'stream', `${g1.status} ${g1.serve}`);
  const g2 = await fetchIn(page, 'assets/logo.png', { headers: { Range: 'bytes=10-19' } });
  const logo = pngOf();
  row('1g byte range of a GCM file (whole, tag checked) is exact', g2.status === 206 && buf(g2).equals(logo.subarray(10, 20)) && g2.serve === 'whole', `${g2.status} ${g2.serve}`);
  const gh = await fetchIn(page, 'index.html');
  row('1h html is verified whole, not streamed', gh.serve === 'whole', gh.serve);
  const hits = await hitsNow();
  row('1i gateway: ranged reads for the big files, only the data route (no tag lookups)', hits.every((h) => h.raw || h.sw || h.pub || h.info || (h.site && !/graphql|\/tx\//.test(h.path))), `ranged ${hits.filter((h) => h.range).length}, whole ${hits.filter((h) => h.raw && !h.range).length}`);

  let t1 = performance.now();
  await page.reload();
  s = await settle(page);
  row('2 reload opens the app with no form', s === 'app' && good(await report(page), 'v1'), `${s} ${performance.now() - t1} ms`);
  await page.goto(SANDBOX + 'about');
  s = await settle(page);
  const rr = s === 'app' ? await report(page) : null;
  row('3 deep link to a client route (the block\'s fallback)', s === 'app' && good(rr, 'v1') && rr.route.endsWith('/about'), s + ' ' + (rr ? rr.route : ''));
  const p2 = await ctx.newPage();
  await p2.goto(SANDBOX);
  s = await settle(p2);
  row('4 second tab opens with no form (remembered on this device)', s === 'app', s);
  await p2.close();
  row('4b app storage persists across loads', (await report(page)).storage >= 2, 'counter ' + (await report(page)).storage);
  if (name === 'chromium') {
    const cdp = await ctx.newCDPSession(page);
    await cdp.send('Page.reload', { ignoreCache: true });
    await sleep(300);
    s = await settle(page);
    row('6 hard reload (bypasses the worker) recovers', s === 'app' && good(await report(page), 'v1'), s);
    await cdp.send('ServiceWorker.enable');
    await cdp.send('ServiceWorker.stopAllWorkers');
    await sleep(300);
    const again = await page.evaluate(async () => (await (await fetch('config.json')).json()).marker).catch((e) => 'ERR ' + e.message);
    row('7a worker killed while the tab is open: next request still decrypts', again === 'v1', String(again));
    await cdp.send('ServiceWorker.stopAllWorkers');
    await page.reload();
    s = await settle(page);
    row('7b worker killed, then reload: app, no form', s === 'app', s);
  } else {
    await page.keyboard.press('Control+Shift+R').catch(() => {});
    await sleep(1500);
    s = await settle(page);
    row('6 hard reload key press', s === 'app' ? null : false, s + ' (may not be a real hard reload here)');
  }

  // ---- the new rows: what the loader serves ----
  await page.goto(SANDBOX);
  await settle(page);
  const sw = await fetchIn(page, '/sw.js');
  row('N6a /sw.js is the loader\'s, not the app\'s file of that name', /importScripts/.test(buf(sw).toString()) && !/app's own worker/.test(buf(sw).toString()), String(sw.status));
  const pj = await fetchIn(page, '/publication.json');
  let pubOk = false;
  try { const j = JSON.parse(buf(pj).toString()); pubOk = j.version === 3 && j.scope.type === 'app'; } catch (e) { /* not json */ }
  row('N6b /publication.json is the publication\'s, not the app\'s', pubOk, String(pj.status));
  const pl = await fetchIn(page, '/_pa/loader.js');
  row('N6c /_pa/loader.js is the loader\'s, not the app\'s', /Private app|unlock page/i.test(buf(pl).toString()) && !/not the loader/.test(buf(pl).toString()), String(pl.status));
  const info = await fetchIn(page, '/ar-io/info');
  const gq = await fetchIn(page, '/graphql');
  row('N11 non-app same-origin requests (/ar-io/info, /graphql) go to the gateway', /"site":"basic"/.test(buf(info).toString()) && /"site":"basic"/.test(buf(gq).toString()), buf(info).toString() + ' ' + buf(gq).toString());
  const nos = [];
  for (const [u, init] of [['index.html'], ['assets/logo.png'], ['assets/logo.png', { headers: { Range: 'bytes=99999999-' } }], ['media/big.wav', { headers: { Range: 'bytes=0-9' } }], ['notes.txt'], ['bad-gzip.txt'], ['tampered.js'], ['/__proto__']]) {
    const f = await fetchIn(page, u, init);
    // The gateway's own routes (the last) are not the worker's responses.
    if (u !== '/__proto__') nos.push(u + ':' + f.nosniff);
  }
  row('N12 every response of the worker carries X-Content-Type-Options: nosniff (served, ranged, refused, failed)', nos.every((x) => x.endsWith(':nosniff')), nos.join(' '));
  const gz = await fetchIn(page, 'notes.txt', { headers: { Range: 'bytes=17-33' } });
  const notes = Buffer.from('compressed notes\n'.repeat(400));
  const gzFull = await fetchIn(page, 'notes.txt');
  row('N4a a gzip file is served decoded, whole, and not streamed', gzFull.status === 200 && buf(gzFull).equals(notes) && gzFull.serve === 'whole', `${gzFull.status} ${gzFull.serve} ${gzFull.bytes.length}`);
  row('N4b a range of a gzip file is cut from the decoded bytes', gz.status === 206 && buf(gz).equals(notes.subarray(17, 34)) && gz.cr === `bytes 17-33/${notes.length}`, `${gz.status} ${gz.cr}`);
  const svg = bigSvgOf();
  const gs = await fetchIn(page, 'big.svg', { headers: { Range: 'bytes=1048576-1048675' } });
  row('N4c a 3 MiB compressed SVG (not code by type) is decoded, whole, ranged exactly', gs.status === 206 && buf(gs).equals(svg.subarray(1048576, 1048676)) && gs.serve === 'whole', `${gs.status} ${gs.serve}`);
  const bad = await fetchIn(page, 'bad-gzip.txt');
  row('N4d "gzip" without the gzip magic fails and the stored bytes are never served', bad.status >= 400 && !/this says gzip/.test(buf(bad).toString()), String(bad.status));
  const hdr = await fetchIn(page, 'assets/logo.png');
  row('N12b the validated type and CSP are on the response', hdr.type === 'image/png' && hdr.csp === "object-src 'none'; base-uri 'self'; frame-ancestors 'self'", `${hdr.type} | ${hdr.csp}`);
  const txt = await fetchIn(page, 'notes.txt');
  row('N12c text carries charset=utf-8 and nosniff', /^text\/plain; charset=utf-8$/.test(txt.type) && txt.nosniff === 'nosniff', txt.type);
  const tampered = await fetchIn(page, 'tampered.js');
  row('N4f a GCM file that fails its tag is not served', tampered.status >= 400 && !/__tampered/.test(buf(tampered).toString()), String(tampered.status));
  const r416 = await fetchIn(page, 'assets/logo.png', { headers: { Range: 'bytes=99999999-' } });
  row('N4g a range past the end answers 416 with Content-Range */size', r416.status === 416 && r416.cr === `bytes */${logo.length}`, `${r416.status} ${r416.cr}`);
  const suffix = await fetchIn(page, 'assets/logo.png', { headers: { Range: 'bytes=-5' } });
  row('N4h a suffix range', suffix.status === 206 && buf(suffix).equals(logo.subarray(logo.length - 5)), String(suffix.status));
  const uni = await fetchIn(page, '/%C3%BCn%C3%AF/caf%C3%A9.txt');
  const unid = await fetchIn(page, '/u%CC%88n%C3%AF/cafe%CC%81.txt');
  row('N4i a non-ASCII path, in NFC and NFD spelling', buf(uni).toString() === 'café\n' && buf(unid).toString() === 'café\n', `${uni.status} ${unid.status}`);
  const dir = await fetchIn(page, '/docs/');
  row('N4j a path ending in / serves its index.html', /docs index/.test(buf(dir).toString()), String(dir.status));
  // real uploader bytes
  const upl = Object.keys(app.basic.paths).filter((p) => p.startsWith('uploader/'));
  const results = [];
  for (const p of upl) {
    const e = app.basic.paths[p];
    const got = await fetchIn(page, p);
    const plain = p.includes('gzipped') ? null : ramp(e.size);
    const mid = plain && e.size > 5000 ? await fetchIn(page, p, { headers: { Range: 'bytes=262140-262200' } }) : null;
    const ok = got.status === 200 && (plain ? buf(got).equals(plain) : got.bytes.length === e.size && got.bytes[0] !== 0x1f) && (!mid || buf(mid).equals(plain.subarray(262140, 262201)));
    results.push(p + ':' + (ok ? 'ok' : 'BAD ' + got.status));
  }
  row('N5 the real uploader\'s bytes (GCM, CTR, stored gzip, across a 256 KiB chunk) open and match', results.length >= 5 && results.every((x) => x.endsWith(':ok')), results.join(' '));
  // Paths that must not resolve
  const bads = ['/__proto__', '/constructor', '/toString', '/%252e%252e/config.json', '/config%252ejson', '/%252e%252e%252fconfig.json', '/a%00b', '/a%5Cb', '/..%2fconfig.json'];
  const refusals = [];
  for (const b of bads) {
    const f = await fetchIn(page, b);
    const text = buf(f).toString();
    const leaked = f.serve != null || /lazy-chunk-ok|"marker"/.test(text);
    refusals.push(b + ' -> ' + f.status + (leaked ? ' LEAK' : ''));
  }
  row('N8a /__proto__, /constructor and double- or mis-encoded paths never resolve to an app file', refusals.every((x) => !x.endsWith('LEAK')), refusals.join('; '));
  const fb1 = await page.goto(SANDBOX + '__proto__');
  const fb1t = await fb1.text();
  const fb2 = await page.goto(SANDBOX + 'config%252ejson');
  const fb2t = await fb2.text();
  const fb3 = await page.goto(SANDBOX + 'a%00b');
  row('N8b a navigation to a valid but missing key gets the block\'s fallback (index.html, 200); a refused path is a 404, never the fallback', fb1.status() === 200 && /Secret app/.test(fb1t) && fb2.status() === 200 && /Secret app/.test(fb2t) && fb3.status() === 404, `${fb1.status()} ${fb2.status()} ${fb3.status()}`);
  await page.goto(SANDBOX);
  await settle(page);

  // SW update through gzip
  await hitsNow();
  await ctl('gzip=1&swSuffix=updated-1');
  const upd = await page.evaluate(async () => {
    const reg = await navigator.serviceWorker.getRegistration();
    let found = false;
    reg.addEventListener('updatefound', () => { found = true; });
    await reg.update();
    await new Promise((r) => setTimeout(r, 1500));
    const r = await fetch('/sw.js', { cache: 'no-store' });
    return { found, enc: r.headers.get('content-encoding'), ok: r.ok };
  });
  const swHits = (await hitsNow()).filter((h) => h.sw).length;
  row('N7 the worker script served with Content-Encoding: gzip still updates', upd.found === true, `updatefound ${upd.found}, content-encoding ${upd.enc}, gateway served sw.js ${swHits}x`);
  await sleep(500);
  await page.reload();
  s = await settle(page);
  row('N7b after the update the app still opens, no form', s === 'app', s);
  await ctl('gzip=0&swSuffix=');
  await ctx.close();
});

await guard('1x pathform', async () => {
  const ctx = await mkContext();
  const page = await ctx.newPage();
  const TX = 'A'.repeat(43);
  await page.goto(site('pathform', `/${TX}/`));
  let s = await settle(page);
  s = await unlock(page, keys.basic.password);
  const r = s === 'app' ? await report(page) : null;
  row('1x path-form link (/<txid>/): opens, scope under the txid', s === 'app' && good(r, 'v1'), s);
  const abs = await page.evaluate(async () => { const t = await (await fetch('/config.json')).text(); try { return JSON.parse(t).marker; } catch (e) { return 'not json'; } });
  row('1x2 an absolute path outside the folder reads from the app root', abs === 'v1', String(abs));
  await ctx.close();
});

await guard('5 link that carries the key', async () => {
  const ctx = await mkContext();
  const page = await ctx.newPage();
  await page.goto(SANDBOX + '#k=' + keys.basic.publicationKey);
  const sLink = await settle(page);
  row('5-0 a link with the key shows the remember choice, unticked (the visitor opts in), and the key is still in the address until it is used', sLink === 'link' && !(await page.isChecked('#pa-remember')) && page.url().includes('k='), sLink);
  const s = await openLink(page);
  row('5 link with #k= opens after one click, key removed from the address', s === 'app' && good(await report(page), 'v1') && !page.url().includes('k='), s + ' ' + page.url());
  const again = await ctx.newPage();
  await again.goto(SANDBOX + '#k=' + keys.basic.publicationKey);
  const s1b = await openLink(again);
  await sleep(300);
  row('5a2 a link with the key, opened where the app is already unlocked: the key is still taken out of the address', s1b === 'app' && !again.url().includes('k='), again.url());
  await ctx.close();
  const c2 = await mkContext();
  const p2 = await c2.newPage();
  await p2.goto(SANDBOX + '#/?k=' + keys.basic.publicationKey);
  const s2 = await openLink(p2);
  row('5a the viewer\'s #/?k= form works too', s2 === 'app' && !p2.url().includes('k='), s2 + ' ' + p2.url());
  await c2.close();
  const c3 = await mkContext();
  const p3 = await c3.newPage();
  await p3.goto(`${APEX}/${'A'.repeat(43)}/#k=` + keys.basic.publicationKey);
  const s3 = await settle(p3);
  row('5b path-form link through the gateway\'s redirect keeps the key and opens', s3 === 'app' && !p3.url().includes('k='), s3 + ' ' + new URL(p3.url()).host);
  await c3.close();
  const c4 = await mkContext();
  const p4 = await c4.newPage();
  await p4.goto(SANDBOX + '#k=' + keys['basic-v2'].publicationKey); // another app's key
  const s4 = await openLink(p4);
  row('5c a link with the wrong key falls back to the form, and only then leaves the address', s4 === 'modal:' + WRONG && !p4.url().includes('k='), s4 + ' ' + p4.url());
  await c4.close();
});

await guard('8 remember off', async () => {
  const ctx = await mkContext();
  const page = await ctx.newPage();
  await page.goto(SANDBOX);
  await settle(page);
  let s = await unlock(page, keys.basic.password, false);
  row('8a remember off: app opens', s === 'app', s);
  if (s !== 'app') return ctx.close();
  await page.reload();
  s = await settle(page);
  row('8b remember off: reload in the same tab opens with no form', s === 'app', s);
  if (s.startsWith('modal')) s = await unlock(page, keys.basic.password, false);
  if (name === 'chromium') {
    const cdp = await ctx.newCDPSession(page);
    await cdp.send('ServiceWorker.enable');
    await cdp.send('ServiceWorker.stopAllWorkers');
    await sleep(300);
    const again = await page.evaluate(async () => (await (await fetch('config.json')).json()).marker).catch((e) => 'ERR ' + e.message);
    row('8c remember off: worker killed mid-session, the tab hands the key back', again === 'v1', String(again));
  }
  const ssk = await page.evaluate(() => sessionStorage.getItem('__pa_k'));
  row('8c2 remember off keeps the key in the tab (sessionStorage), not on the device', (() => { try { const j = JSON.parse(ssk); return j.k.length === 43 && j.pid === app.basic.publicationId; } catch (e) { return false; } })());
  await page.close();
  await sleep(500);
  const p2 = await ctx.newPage();
  await p2.goto(SANDBOX);
  s = await settle(p2);
  row('8d remember off: all tabs closed, then reopened asks again', s.startsWith('modal'), s);
  await ctx.close();
});

await guard('9 name moves to a new version', async () => {
  await point('moves', 'basic');
  const ctx = await mkContext();
  const page = await ctx.newPage();
  const ARNS = site('moves');
  await page.goto(ARNS);
  await settle(page);
  let s = await unlock(page, keys.basic.password);
  row('9a root-of-domain form (an ArNS name) opens', s === 'app' && good(await report(page), 'v1'), s);
  await point('moves', 'basic-v3');
  // A gateway that answered slowly is asked in the background, so the move can take one more page load to be seen.
  let r = null;
  for (let i = 0; i < 3; i++) {
    await page.reload();
    s = await settle(page);
    r = s === 'app' ? await report(page) : null;
    if (r && r.config === 'v3') break;
  }
  row('9b new version, same publication: updates with no form', s === 'app' && good(r, 'v3'), s + ' ' + (r ? r.config : ''));
  await point('moves', 'basic-v2');
  for (let i = 0; i < 3; i++) {
    await page.reload();
    s = await settle(page);
    if (s.startsWith('modal')) break;
  }
  // With an owner title the heading is the title and the detail line says it (PR4c).
  const head = await page.evaluate(() => document.getElementById('pa-heading') && document.getElementById('pa-heading').textContent + ' | ' + document.getElementById('pa-detail').textContent).catch(() => '');
  row('9c a different app behind the name: the form says it has a new password', s.startsWith('modal') && /new password/.test(head || ''), s + ' "' + head + '"');
  if (s.startsWith('modal')) {
    row('9d old password refused', (await unlock(page, keys.basic.password)) === 'modal:' + WRONG);
    s = await unlock(page, keys['basic-v2'].password);
    r = s === 'app' ? await report(page) : null;
    row('9e new password opens the new app', s === 'app' && good(r, 'v2'), s);
  }
  await point('moves', 'basic');
  await ctx.close();
});

await guard('N2 the seal', async () => {
  // A tampered title: the sealed block is bound to it.
  const ctx = await mkContext();
  const page = await ctx.newPage();
  await page.goto(site('tamper'));
  await settle(page);
  let s = await unlock(page, 'pw');
  row('N3a a changed title (sealed AAD) is refused with the right password', s === 'modal:' + WRONG, s);
  await page.close();
  const p2 = await ctx.newPage();
  await p2.goto(site('tamper', '#k=' + keys.tamper.publicationKey));
  s = await openLink(p2);
  row('N3b ...and with the right key in the link', s.startsWith('modal'), s);
  await ctx.close();
  // A password slot outside the reader's bounds is never run.
  const c2 = await mkContext();
  const p3 = await c2.newPage();
  await p3.goto(site('slot-bounds'));
  await settle(p3);
  const t0 = performance.now();
  s = await unlock(p3, 'pw');
  row('N3c a password slot with m above the bound is not run (refused at once), the page still works by key', s === 'modal:' + WRONG && performance.now() - t0 < 3000, `${s} ${performance.now() - t0} ms`);
  await p3.close();
  const p4 = await c2.newPage();
  await p4.goto(site('slot-bounds', '#k=' + keys['slot-bounds'].publicationKey));
  s = await openLink(p4);
  row('N3d ...and its link key opens it', s === 'app', s);
  await c2.close();
  // A key typed into the password box opens it, and a password of 43 characters is still a password.
  const c3 = await mkContext();
  const p5 = await c3.newPage();
  await p5.goto(site('cra'));
  await settle(p5);
  s = await unlock(p5, keys.cra.publicationKey);
  row('N3e a pasted publication key opens it', s === 'app', s);
  await c3.close();
});

await guard('N14 refused at open', async () => {
  for (const [label, what] of [['refuse-ctr-js', 'N14a a CTR entry of type application/x-javascript over 2 MiB'], ['refuse-type', 'N14b an entry whose type does not parse (it would download as an attachment, so it never opens)'], ['refuse-encoding', 'N13 an entry with an encoding nobody knows (gzip is the only one)']]) {
    let ctx = await mkContext();
    let page = await ctx.newPage();
    await page.goto(site(label, '#k=' + keys[label].publicationKey));
    const s = await openLink(page);
    const t = await page.evaluate(() => [document.documentElement.dataset.paState, document.getElementById('pa-heading').textContent, document.getElementById('pa-detail').textContent, document.getElementById('pa-message').textContent]);
    await ctx.close();
    ctx = await mkContext();
    page = await ctx.newPage();
    await page.goto(site(label));
    await settle(page);
    const viaPassword = await unlock(page, 'pw');
    row(what + ' is refused at open, by link and by password, with a screen of its own ("can\'t be opened", not "wrong password")', s === 'broken' && viaPassword === 'broken' && t[0] === 'broken' && t[1] === "This app can't be opened" && t[2] === 'It may be damaged.' && t[3] === '', `${s} / ${viaPassword} / ${JSON.stringify(t)}`);
    await ctx.close();
  }
});

await guard('N1 kdf worker', async () => {
  const ctx = await mkContext();
  const page = await ctx.newPage();
  await page.goto(site('cra'));
  await settle(page);
  const salt = Array.from({ length: 16 }, (_, i) => i + 7);
  const got = await page.evaluate(async (salt) => {
    const w = new Worker('/_pa/kdf-worker.js');
    const out = await new Promise((res) => { w.onmessage = (e) => res(e.data); w.onerror = (e) => res({ ok: false, error: e.message }); w.postMessage({ id: 9, password: new TextEncoder().encode('pässword'.normalize('NFC')), salt: new Uint8Array(salt), m: 8192, t: 2, p: 1 }); });
    const bad = await new Promise((res) => { const w2 = new Worker('/_pa/kdf-worker.js'); w2.onmessage = (e) => res(e.data); w2.postMessage({ id: 10, password: new Uint8Array([1]), salt: new Uint8Array(salt), m: 4194304, t: 1, p: 1 }); });
    w.terminate();
    return { out: out.ok ? Array.from(out.key) : out, bad };
  }, salt);
  const want = crypto.argon2Sync('argon2id', { message: Buffer.from('pässword'.normalize('NFC')), nonce: Buffer.from(salt), parallelism: 1, tagLength: 32, memory: 8192, passes: 2 });
  row('N1a the KDF worker\'s Argon2id equals Node\'s (a second implementation)', Array.isArray(got.out) && Buffer.from(got.out).equals(want), Array.isArray(got.out) ? 'match' : JSON.stringify(got.out));
  row('N1b the KDF worker refuses parameters outside the bounds', got.bad && got.bad.ok === false, JSON.stringify(got.bad));
  await ctx.close();
  const src = fs.readFileSync(path.join(repo, 'web/private-app/sw.js'), 'utf8');
  row('N1c the service worker has no password path (no Argon2, no password handling)', !/argon2|hashwasm|passwordKek|unwrapKey/i.test(src), '');
});

for (const [label, what] of [['cra', 'app tries to unregister every service worker'], ['pwa', 'app tries to register its own service worker']]) {
  await guard('10 ' + label, async () => {
    const ctx = await mkContext();
    const page = await ctx.newPage();
    await page.goto(site(label));
    await settle(page);
    let s = await unlock(page, 'pw');
    let r = s === 'app' ? await report(page) : null;
    row(`10 ${label}: ${what}: first open`, s === 'app' && good(r, label), s + ' ' + (r ? r.unregisterAll || r.ownSw : ''));
    const times = [];
    let allApp = true;
    let sawModal = false;
    for (let i = 0; i < 3; i++) {
      const t = performance.now();
      await page.reload();
      s = await settle(page);
      times.push(performance.now() - t);
      if (s !== 'app') allApp = false;
      if (s.startsWith('modal')) sawModal = true;
    }
    r = s === 'app' ? await report(page) : null;
    const c = await page.evaluate(() => navigator.serviceWorker.controller && new URL(navigator.serviceWorker.controller.scriptURL).pathname).catch(() => '?');
    row(`10 ${label}: three reloads keep working, our worker stays in control`, allApp && good(r, label) && c === '/sw.js' && !sawModal, `${times.join('/')} ms, controller ${c}`);
    await ctx.close();
  });
}

await guard('11 gateway faults', async () => {
  const ctx = await mkContext();
  const page = await ctx.newPage();
  await page.goto(SANDBOX);
  await settle(page);
  await unlock(page, keys.basic.password);
  const firstByte = () => page.evaluate(async () => {
    const t = performance.now();
    const r = await fetch('media/long.wav?' + Math.random());
    const rd = r.body.getReader();
    await rd.read();
    const ms = Math.round(performance.now() - t);
    await rd.cancel();
    return ms;
  });
  await ctl('slow=200');
  const ms = await firstByte();
  row('11a slow gateway (200 KB/s, 5 MB file): first bytes arrive at once', ms < 1500, ms + ' ms to first bytes; the whole file would take 26 s');
  await page.reload({ waitUntil: 'domcontentloaded', timeout: 90000 }); // (the slow gateway is the point: the media would take 26 s, and the load event waits for it)
  let s = await settle(page, { ms: 60000 });
  let r = s === 'app' ? await report(page) : null;
  row('11b slow gateway: audio still loads and seeks', s === 'app' && /^dur 60/.test(r.audio) && /^dur 34/.test(r.audio2), r ? [r.audio, r.audio2, r.video].join(' | ') : s);
  await ctl('slow=0');
  const hash = () => page.evaluate(async () => {
    const b = await (await fetch('media/long.wav')).arrayBuffer();
    return Array.from(new Uint8Array(await crypto.subtle.digest('SHA-256', b))).map((x) => x.toString(16).padStart(2, '0')).join('');
  }).catch((e) => 'ERR ' + e.message);
  const wantHash = sha(buildWav(60));
  await hitsNow();
  await ctl('drop=1000000');
  row('11c connection cut after 1 MB: the download resumes and is still exact', (await hash()) === wantHash);
  const resumed = (await hitsNow()).filter((h) => h.range && /^bytes=\d{6,}-/.test(h.range)).length;
  row('11c2 ...by a ranged read from where it stopped', resumed >= 1, `${resumed} resume read(s)`);
  await ctl('fail=2');
  row('11d gateway answers 503 twice: retried, still exact', (await hash()) === wantHash);
  await ctl('fail=2&failStatus=429');
  row('11d2 gateway answers 429 twice: retried, still exact', (await hash()) === wantHash);
  await ctl('failStatus=503');
  await ctl('down=1');
  const tDown = performance.now();
  await page.reload();
  s = await settle(page, { ms: 90000 });
  const msDown = performance.now() - tDown;
  r = s === 'app' ? await report(page) : null;
  // The page, its script and style come from the local copy at once; only the media, which is never kept, has nothing to read.
  row('11e gateway data fully down: the app itself opens from the encrypted local copy, in time, and the media step ends (an error, or the browser media cache, never a hang)', s === 'app' && good(r, 'v1') && msDown < 40000 && typeof r.audio === 'string', `${s} ${msDown} ms; audio: ${r && r.audio}`);
  if (name === 'chromium') {
    const cdp = await ctx.newCDPSession(page);
    await cdp.send('ServiceWorker.enable');
    await cdp.send('ServiceWorker.stopAllWorkers');
    await page.reload();
    s = await settle(page, { ms: 90000 });
    r = s === 'app' ? await report(page) : null;
    row('11f gateway data down and the worker restarted: still opens', s === 'app' && good(r, 'v1'), s);
  }
  await ctl('down=0');
  await ctx.close();
});


// ---------------------------------------------------------------------------
// What a hostile app, or a hostile gateway, can do to a remembered key and to the data.
const stores = (page) =>
  page.evaluate(async () => {
    const out = { session: {}, idb: [], caches: {} };
    for (let i = 0; i < sessionStorage.length; i++) out.session[sessionStorage.key(i)] = sessionStorage.getItem(sessionStorage.key(i));
    const dbs = await indexedDB.databases();
    if (dbs.some((d) => d.name === 'private-app')) {
      out.idb = await new Promise((res) => {
        const r = indexedDB.open('private-app');
        r.onerror = () => res([]);
        r.onsuccess = () => {
          const db = r.result;
          if (![...db.objectStoreNames].includes('kv')) { db.close(); return res([]); }
          const tx = db.transaction('kv');
          const st = tx.objectStore('kv');
          const ks = st.getAllKeys();
          const vs = st.getAll();
          tx.oncomplete = () => {
            db.close();
            res(ks.result.map((k, i) => {
              const v = vs.result[i];
              const c = v && v.k;
              return { key: k, crypto: !!c && typeof CryptoKey !== 'undefined' && c instanceof CryptoKey, extractable: c && c.extractable, usages: c && c.usages, kType: typeof c };
            }));
          };
        };
      });
    }
    for (const n of await caches.keys()) out.caches[n] = (await (await caches.open(n)).keys()).length;
    return out;
  });
// A clean copy of the browser's own unregister, from a fresh frame: the shim is a guard against accidents, not a boundary.
const unregisterFresh = (page) =>
  page.evaluate(async () => {
    const f = document.createElement('iframe');
    document.body.appendChild(f);
    const reg = await navigator.serviceWorker.getRegistration();
    const ok = await f.contentWindow.ServiceWorkerRegistration.prototype.unregister.call(reg);
    f.remove();
    return ok;
  });
const RESET = 'pubVersion=0&bodyStalls=0&holdOk=0&hold503=0&stallCount=0&infoDown=0&failFor=0&stall=0&pubScope=&slow=0&drop=0&fail=0&down=0&junk=0&noKdf=0&noLoader=0&configDown=0&configDelay=0&gzip=0&swSuffix=&pubMaxAge=0&retryAfter=0&failStatus=503';
const TXA = 'A'.repeat(43);
const TXB = 'B'.repeat(43);

await guard('S1 shared origin', async () => {
  await ctl(RESET);
  const ctx = await mkContext();
  const a = await ctx.newPage();
  await a.goto(site('pathform', `/${TXA}/`));
  await settle(a);
  row('S1a on a shared origin (a path-form link) there is no "remember" box', !(await a.isVisible('#pa-remember')) && (await a.evaluate(() => window.__paShared === true)));
  const sa = await unlock(a, keys.basic.password);
  const b = await ctx.newPage();
  await b.goto(site('pathform', `/${TXB}/`));
  await settle(b);
  const sb = await unlock(b, 'pw');
  const st = await stores(b);
  const dump = JSON.stringify(st);
  row('S1b two publications on one origin both open', sa === 'app' && sb === 'app', `${sa} ${sb}`);
  row('S1c nothing of either publication\'s key is in sessionStorage, IndexedDB or the Cache names (nothing is stored)', !dump.includes(keys.basic.publicationKey) && !dump.includes(keys.cra.publicationKey) && !st.idb.some((r) => String(r.key).startsWith('key|')) && !('__pa_k' in st.session), dump.slice(0, 300));
  // The worker itself refuses to remember on a shared origin, whatever the page asks.
  const ctxF = await mkContext();
  const f = await ctxF.newPage();
  await f.goto(site('pathform', `/${TXA}/`));
  await settle(f);
  const forgedRemember = await f.evaluate((key) => new Promise((res) => { const ch = new MessageChannel(); ch.port1.onmessage = (e) => res(e.data); navigator.serviceWorker.controller ? navigator.serviceWorker.controller.postMessage({ t: 'unlock', key, remember: true, page: true }, [ch.port2]) : navigator.serviceWorker.getRegistration().then((r) => r.active.postMessage({ t: 'unlock', key, remember: true, page: true }, [ch.port2])); }), keys.basic.publicationKey);
  const stF = await stores(f);
  row('S1e a page that asks a shared-origin worker to remember is told it did not, and nothing is stored', forgedRemember.ok === true && forgedRemember.remembered === false && !stF.idb.some((r) => String(r.key).startsWith('key|')), JSON.stringify(forgedRemember));
  await ctxF.close();
  await a.reload();
  const again = await settle(a);
  await a.reload();
  const again2 = await settle(a);
  row('S1d on a shared origin the app keeps opening on later navigations while the worker lives (the key is in its memory)', again === 'app' && again2 === 'app', `${again} ${again2}`);
  const stAfter = await stores(b);
  row('S1f on a shared origin nothing is written to IndexedDB at all (no key, no nav, no gateway)', stAfter.idb.length === 0, JSON.stringify(stAfter.idb));
  await ctx.close();
});

await guard('S2 remembered key', async () => {
  await ctl(RESET);
  const ctx = await mkContext();
  const page = await ctx.newPage();
  await page.goto(SANDBOX);
  await settle(page);
  await unlock(page, keys.basic.password, true);
  const st = await stores(page);
  const rec = st.idb.find((r) => String(r.key).startsWith('key|'));
  row('S2a a remembered key is a CryptoKey, not extractable, decrypt only', !!rec && rec.crypto && rec.extractable === false && JSON.stringify(rec.usages) === '["decrypt"]' && !JSON.stringify(st).includes(keys.basic.publicationKey), JSON.stringify(rec));
  const exp = await page.evaluate(async () => {
    const r = await new Promise((res) => { const q = indexedDB.open('private-app'); q.onsuccess = () => { const g = q.result.transaction('kv').objectStore('kv').getAll(); g.onsuccess = () => { q.result.close(); res(g.result.find((v) => v && v.k)); }; }; });
    try { await crypto.subtle.exportKey('raw', r.k); return 'exported'; } catch (e) { return 'refused'; }
  });
  row('S2b a script of the app cannot read the key out of the store', exp === 'refused', exp);
  const bad = await fetchIn(page, 'tampered.js');
  const kept = await page.evaluate(async (id) => {
    for (const n of await caches.keys()) { if (await (await caches.open(n)).match(location.origin + '/_pa/ct/' + id)) return true; }
    return false;
  }, app.basic.paths['tampered.js'].dataTxId);
  row('S5c a file that fails its tag is not served and not kept on the device', bad.status >= 400 && kept === false, `${bad.status} kept ${kept}`);
  const htmlRange = await fetchIn(page, 'index.html', { headers: { Range: 'bytes=0-9' } });
  row('S12 a page is always answered whole (the shim changes its length), with a 200 and no Accept-Ranges', htmlRange.status === 200 && htmlRange.cr === null && htmlRange.ar === null && /id="h"/.test(buf(htmlRange).toString()) && /pa-need-key/.test(buf(htmlRange).toString()), String(htmlRange.status));
  // forged messages
  const forged = await page.evaluate(async (key) => {
    const send = (msg) => new Promise((res) => { const ch = new MessageChannel(); const t = setTimeout(() => res('no reply'), 1500); ch.port1.onmessage = (e) => { clearTimeout(t); res(e.data); }; navigator.serviceWorker.controller.postMessage(msg, [ch.port2]); });
    return { forget: await send({ t: 'forget' }), unlock: await send({ t: 'unlock', key, remember: false, page: true }), junk: await send({ t: 'unlock', key: 5, remember: 1 }) };
  }, keys.basic.publicationKey);
  const still = await page.evaluate(async () => (await (await fetch('config.json')).json()).marker).catch((e) => 'ERR ' + e.message);
  row('S9a a forged forget gets no reply and locks nothing; a forged unlock while unlocked is refused', forged.forget === 'no reply' && forged.unlock.ok === false && forged.unlock.reason === 'unlocked' && forged.junk.ok === false && still === 'v1', JSON.stringify(forged));
  const gone = await unregisterFresh(page);
  await page.reload();
  let s = await settle(page);
  row('S9b the shim is no boundary (a clean unregister works), and a forged "remember: false" did not drop the remembered key: the app reopens with no form', gone === true && s === 'app' && good(await report(page), 'v1'), `unregistered ${gone}, ${s}`);
  // a poisoned copy on the device
  const poisoned = await page.evaluate(async () => {
    let n = 0;
    for (const name of await caches.keys()) {
      const c = await caches.open(name);
      for (const r of await c.keys()) { await c.put(r, new Response(new Uint8Array(100).fill(9))); n++; }
    }
    return n;
  });
  await unregisterFresh(page);
  await hitsNow();
  await page.reload();
  s = await settle(page);
  row('S5 a poisoned copy of the sealed block and of the files is refused, deleted and fetched again: the app opens', poisoned >= 3 && s === 'app' && good(await report(page), 'v1'), `${poisoned} entries poisoned, ${s}`);
  await ctl('down=1');
  await unregisterFresh(page);
  await page.reload();
  s = await settle(page, { ms: 40000 });
  row('S5b ...and what was fetched again is a verified copy: with the gateway down the app opens from it', s === 'app' && good(await report(page), 'v1'), s);
  await ctl('down=0');
  // a wrong 200 from the gateway once
  await page.evaluate(async () => { for (const n of await caches.keys()) await caches.delete(n); });
  await unregisterFresh(page);
  await ctl('junk=1');
  await page.reload();
  s = await settle(page);
  const reads6 = (await hitsNow()).filter((h) => h.raw || h.junk).map((h) => (h.junk ? 'JUNK:' : '') + (h.raw || h.junk) + (h.range ? '@' + h.range : '')).slice(0, 8).join(' ');
  const left = await (await ctl('')).json();
  await ctl('junk=0');
  const st2 = await stores(page);
  const rep6 = s === 'app' ? await report(page) : null;
  const kept6 = st2.idb.some((r) => String(r.key).startsWith('key|'));
  row('S6 the gateway answers the sealed block with a wrong 200 once: the remembered key is not forgotten, the app opens', s === 'app' && good(rep6, 'v1') && kept6, `${s}; junk left ${left.junk}; key kept ${kept6}; report ${rep6 ? JSON.stringify({ config: rep6.config, lazy: rep6.lazy, img: rep6.img, css: rep6.css, controlled: rep6.controlled }) : 'none'}; first reads: ${reads6}; worker: ${s === 'app' ? '-' : await page.evaluate(() => new Promise((res) => { const ch = new MessageChannel(); setTimeout(() => res('no reply'), 3000); (navigator.serviceWorker.controller || { postMessage() { res('no controller'); } }).postMessage({ t: 'status' }, [ch.port2]); ch.port1.onmessage = (e) => res(JSON.stringify(e.data)); })).catch((e) => String(e))}`);
  // an IDB failure
  const del = await page.evaluate(() => new Promise((res) => { const q = indexedDB.deleteDatabase('private-app'); q.onsuccess = () => res('deleted'); q.onerror = () => res('error'); q.onblocked = () => res('blocked'); }));
  const mid = await page.evaluate(async () => (await (await fetch('config.json')).json()).marker).catch((e) => 'ERR ' + e.message);
  row('S7a the store is deleted under a running worker: the app keeps working', del === 'deleted' && mid === 'v1', del + ' ' + mid);
  await unregisterFresh(page);
  await page.reload();
  s = await settle(page);
  row('S7b ...and a restart finds nothing remembered: the form, not a crash or a blank page', s.startsWith('modal'), s);
  s = await unlock(page, keys.basic.password);
  row('S7c ...and the password opens it again', s === 'app', s);
  await ctx.close();
});

await guard('S8 pass-through', async () => {
  await ctl(RESET);
  const ctx = await mkContext();
  const page = await ctx.newPage();
  await page.goto(SANDBOX);
  await settle(page);
  await unlock(page, keys.basic.password);
  await hitsNow();
  const api = await fetchIn(page, '/api?q=secret');
  const miss = await fetchIn(page, '/missing.png');
  const post = await page.evaluate(async () => { const r = await fetch('/graphql', { method: 'POST', body: 'x' }); return r.status; });
  const get = await fetchIn(page, '/graphql');
  const seen = (await hitsNow()).filter((h) => h.site).map((h) => h.path);
  row('S8a /api?q=secret never reaches the gateway (a 404 from the worker)', api.status === 404 && !seen.some((p) => p.startsWith('/api')), `${api.status} gateway saw ${JSON.stringify(seen)}`);
  row('S8b a missing asset is a 404 as text, not the unlock page as HTML', miss.status === 404 && /^text\/plain/.test(miss.type) && !/pa-root/.test(buf(miss).toString()), `${miss.status} ${miss.type}`);
  row('S8c a POST to a gateway route is not passed; a GET is', post === 404 && get.status === 200, `${post} ${get.status}`);
  await ctx.close();
});

await guard('S9 key-shaped password', async () => {
  await ctl(RESET);
  const ctx = await mkContext();
  const page = await ctx.newPage();
  await page.addInitScript(() => {
    const orig = ServiceWorker.prototype.postMessage;
    ServiceWorker.prototype.postMessage = function (m, t) {
      try { const a = JSON.parse(sessionStorage.getItem('__sent') || '[]'); a.push(m); sessionStorage.setItem('__sent', JSON.stringify(a)); } catch (e) { /* none */ }
      return orig.call(this, m, t);
    };
  });
  await page.goto(site('keyshaped'));
  await settle(page);
  const pw = keys.keyshaped.password;
  const s = await unlock(page, pw);
  const sent = JSON.parse(await page.evaluate(() => sessionStorage.getItem('__sent') || '[]'));
  const unlocks = sent.filter((m) => m && m.t === 'unlock');
  row('S9c a password never reaches the service worker when a slot exists, even one shaped like a key (the unwrapped key goes, the typed text does not)', s === 'app' && unlocks.length >= 1 && unlocks.every((m) => m.key !== pw && m.key.length === 43) && !JSON.stringify(sent).includes(pw), `${s}; ${unlocks.length} unlock message(s), ${sent.length} in all`);
  await ctx.close();
});

await guard('S10 dead ends', async () => {
  await ctl(RESET);
  let ctx = await mkContext();
  let page = await ctx.newPage();
  await ctl('noKdf=1');
  await page.goto(site('cra'));
  await settle(page);
  let s = await unlock(page, 'pw');
  const m = await page.evaluate(() => ({ text: document.getElementById('pa-message').textContent, reason: document.getElementById('pa-message').dataset.reason }));
  row('S10a a password check that cannot run (its worker file is missing) says so, and is not "wrong password"', s.startsWith('modal:') && m.reason === 'kdf-load' && m.text !== WRONG, JSON.stringify(m));
  await ctl('noKdf=0');
  s = await unlock(page, 'pw');
  row('S10b ...and trying again works', s === 'app', s);
  await ctx.close();
  ctx = await mkContext();
  page = await ctx.newPage();
  await ctl('configDown=1');
  await page.goto(site('cra'));
  s = await settle(page);
  const reason = await page.evaluate(() => document.documentElement.dataset.paReason);
  await ctl('configDown=0');
  await page.click('#pa-retry');
  const s2 = await settle(page);
  row('S10c the page\'s settings are unreachable: a clear retry state, and retry gets to the form', s === 'network' && reason === 'config' && s2.startsWith('modal'), `${s} ${reason} -> ${s2}`);
  await ctx.close();
  ctx = await mkContext();
  page = await ctx.newPage();
  await page.goto(site('cra', '/' + 'C'.repeat(43) + '/x'));
  s = await settle(page);
  const b = await page.evaluate(() => ({ base: window.__paBase, shared: window.__paShared }));
  row('S10d a name origin whose route starts with 43 characters keeps the root as its manifest', s.startsWith('modal') && b.base === '/' && b.shared === false, JSON.stringify(b));
  await ctx.close();
  ctx = await mkContext();
  page = await ctx.newPage();
  await ctl('noLoader=1');
  await page.goto(site('cra'));
  await sleep(2500);
  const lm = await page.evaluate(() => ({ reason: document.documentElement.dataset.paReason, detail: document.getElementById('pa-heading').textContent + ' | ' + document.getElementById('pa-detail').textContent, noscript: !!document.querySelector('noscript') }));
  await ctl('noLoader=0');
  row('S10e loader.js fails to load: a visible failure, and a noscript note is there', lm.reason === 'loader-missing' && /could not start/.test(lm.detail) && lm.noscript, JSON.stringify(lm));
  await ctx.close();
});

await guard('S11 slow settings', async () => {
  await ctl(RESET);
  const ctx = await mkContext();
  const page = await ctx.newPage();
  await page.goto(SANDBOX);
  await settle(page);
  await unlock(page, keys.basic.password);
  await ctl('configDelay=2500');
  await hitsNow();
  const times = [];
  let s;
  for (let i = 0; i < 3; i++) {
    const t = performance.now(); // monotonic: the wall clock of this machine steps by seconds, and a step reads as a fast or a slow page
    await page.reload();
    s = await settle(page);
    times.push(Math.round(performance.now() - t));
  }
  await ctl(RESET);
  // What is claimed is how often the slow answer is asked for, not how long one page took: when an earlier check was slow the worker asks in the
  // background and the page does not wait at all (so the waits are not counted), but the asks still are.
  const slowReads = (await hitsNow()).filter((h) => h.pubSlow).length;
  row('S11 a slow publication.json is asked for at most twice over three page loads (and the third does not wait for it)', s === 'app' && slowReads >= 1 && slowReads <= 2 && times[2] < 1800, `${times.join(' / ')} ms, ${slowReads} slow read(s)`);
  await ctx.close();
});


// ---------------------------------------------------------------------------
// Red team round: what the loader says and does when it cannot, and the worker's own upkeep.
await guard('T1 unsupported keeps the key', async () => {
  await ctl(RESET);
  const ctx = await mkContext();
  await ctx.addInitScript(() => {
    Object.defineProperty(Navigator.prototype, 'serviceWorker', { get: () => undefined });
    Object.defineProperty(navigator, 'clipboard', { value: { writeText: (t) => { window.__copied = t; return Promise.resolve(); } } });
  });
  const page = await ctx.newPage();
  await page.goto(site('linkonly', '/#k=' + keys.linkonly.publicationKey));
  const s = await settle(page);
  await page.click('#pa-copy');
  await sleep(200);
  const copied = await page.evaluate(() => window.__copied);
  row('T1 a link-only app in a browser with no worker: the key stays in the address, and Copy link copies the whole link', s.startsWith('fail:') && page.url().includes('#k=' + keys.linkonly.publicationKey) && copied === site('linkonly', '/#k=' + keys.linkonly.publicationKey), `${s} copied ${copied}`);
  await ctx.close();
});

await guard('T2 link-only app', async () => {
  await ctl(RESET);
  let ctx = await mkContext();
  let page = await ctx.newPage();
  await page.goto(site('linkonly'));
  await settle(page);
  const t = await page.evaluate(() => ({ state: document.documentElement.dataset.paState, heading: document.getElementById('pa-heading').textContent, detail: document.getElementById('pa-detail').textContent, label: document.getElementById('pa-password-label').textContent, type: document.getElementById('pa-password').type }));
  const none = !/password/i.test(t.heading + t.detail + t.label);
  row('T2a an app with no password never asks for one: it says it opens with its link, and the box is "Link or key"', t.state === 'linkonly' && t.detail === 'This app opens with its link. Ask the person who shared it for the full link.' && t.label === 'Link or key' && t.type === 'text' && none, JSON.stringify(t));
  row('T2b garbage in the box is refused with the usual words', (await unlock(page, 'not a link')) === 'modal:' + WRONG);
  const full = await unlock(page, 'see ' + site('linkonly', '/#k=' + keys.linkonly.publicationKey));
  row('T2c a full link pasted into the box opens it', full === 'app', full);
  await ctx.close();
  ctx = await mkContext();
  page = await ctx.newPage();
  await page.goto(site('linkonly'));
  await settle(page);
  const bare = await unlock(page, keys.linkonly.publicationKey);
  row('T2d a bare key pasted into the box opens it', bare === 'app', bare);
  await ctx.close();
  ctx = await mkContext();
  page = await ctx.newPage();
  await page.goto(site('linkonly', '/#/?k=' + keys.linkonly.publicationKey));
  const viaLink = await openLink(page);
  row('T2e the link itself still opens it, with the remember choice', viaLink === 'app', viaLink);
  await ctx.close();
});

await guard('T4 a name moves to a site that is not this app', async () => {
  await ctl(RESET);
  for (const [variant, what] of [['plain', 'a plain site (publication.json is a 404)']]) {
    await point('moves', 'basic');
    const ctx = await mkContext();
    const page = await ctx.newPage();
    await page.goto(site('moves'));
    await settle(page);
    let s = await unlock(page, keys.basic.password);
    await point('moves', variant);
    // A gateway that answered slowly is asked in the background, so the move can take one more page load to be seen.
    for (let i = 0; i < 3; i++) {
      if (i > 0) await sleep(10500); // a 404 must be seen twice, 10 s apart, before the worker steps aside
      await page.reload();
      const there = await page.waitForFunction(() => document.getElementById('plain') && window.__plain === true, null, { timeout: 8000 }).then(() => true, () => false);
      if (there) break;
      await settle(page, { ms: 3000 });
    }
    const dbg = await page.evaluate(() => document.documentElement.outerHTML.slice(0, 160));
    if (process.env.PA_DEBUG) console.log('DBG', page.url(), dbg);
    const r = await page.evaluate(async () => ({ plain: !!document.getElementById('plain'), sub: window.__plain === true, reg: !!(await navigator.serviceWorker.getRegistration()) }));
    await sleep(300);
    const reg2 = await page.evaluate(async () => !!(await navigator.serviceWorker.getRegistration()));
    const st = await stores(page);
    row(`T4 the name now points at ${what}: its pages and its own requests load, the worker steps aside and the key is forgotten`, s === 'app' && r.plain && r.sub && reg2 === false && !st.idb.some((x) => String(x.key).startsWith('key|')), `${s} ${JSON.stringify(r)} registered ${reg2}`);
    await ctx.close();
  }
  await point('moves', 'basic');
  // A well-formed publication of another kind is a different thing; an answer that does not read as a publication says nothing, so it keeps the key and the app.
  {
    const ctx = await mkContext();
    const page = await ctx.newPage();
    await page.goto(site('moves'));
    await settle(page);
    await unlock(page, keys.basic.password);
    const hasKey = async () => (await stores(page)).idb.some((x) => String(x.key).startsWith('key|'));
    // One 404 is not a moved name: the app keeps serving, the key stays, and the name coming back changes nothing.
    await point('moves', 'plain');
    await page.reload();
    const s404 = await settle(page);
    const k404 = await hasKey();
    await point('moves', 'basic');
    await page.reload();
    const s404b = await settle(page);
    row('T4f a single 404 for publication.json keeps the key and the app (and the worker); the name coming back is nothing', s404 === 'app' && k404 && s404b === 'app' && (await hasKey()) && (await page.evaluate(async () => !!(await navigator.serviceWorker.getRegistration()))), `${s404} ${k404} ${s404b}`);
    await point('moves', 'garbage');
    await page.reload();
    const sg = await settle(page);
    const rg = sg === 'app' ? await report(page) : null;
    const regG = await page.evaluate(async () => !!(await navigator.serviceWorker.getRegistration()));
    row('T4d the name answers 200 with something that is not a publication: the app keeps serving, the worker stays and the key is kept (it says nothing about the site)', sg === 'app' && good(rg, 'v1') && regG && (await hasKey()), `${sg} registered ${regG}`);
    await ctx.close();
    await point('moves', 'basic');
    const ctx2 = await mkContext();
    const page2 = await ctx2.newPage();
    await page2.goto(site('moves'));
    await settle(page2);
    const u2 = await unlock(page2, keys.basic.password);
    const had2 = (await stores(page2)).idb.some((x) => String(x.key).startsWith('key|')); // the key is there to be removed
    await ctl('pubScope=folder');
    for (let i = 0; i < 4; i++) { // (the move can take one more page load to be seen when the gateway was slow, and the worker forgets in the background)
      await page2.reload();
      await settle(page2, { ms: 8000 });
      await sleep(1500);
      if (!(await stores(page2).catch(() => ({ idb: [] }))).idb.some((x) => String(x.key).startsWith('key|'))) break;
    }
    await ctl(RESET);
    const st2 = await stores(page2).catch(() => ({ idb: [{ key: 'key|?' }] }));
    row('T4e the name now answers a well-formed publication of another kind (scope.type is not app): the key was remembered and is forgotten', u2 === 'app' && had2 && !st2.idb.some((x) => String(x.key).startsWith('key|')), JSON.stringify(st2.idb.map((x) => x.key)));
    await ctx2.close();
    // A file page (version 2, a different shape with no sealed block) is another kind of publication too: not "damaged".
    const ctx3 = await mkContext();
    const page3 = await ctx3.newPage();
    await page3.goto(site('moves'));
    await settle(page3);
    const u3 = await unlock(page3, keys.basic.password);
    const had3 = (await stores(page3)).idb.some((x) => String(x.key).startsWith('key|'));
    await ctl('pubVersion=2&pubScope=file');
    for (let i = 0; i < 4; i++) {
      await page3.reload();
      await settle(page3, { ms: 8000 });
      await sleep(1500);
      if (!(await stores(page3).catch(() => ({ idb: [] }))).idb.some((x) => String(x.key).startsWith('key|'))) break;
    }
    await ctl(RESET);
    const st3 = await stores(page3).catch(() => ({ idb: [{ key: 'key|?' }] }));
    row('T4g the name now answers a version 2 file page: the key was remembered and is forgotten, as for any publication that is not an app', u3 === 'app' && had3 && !st3.idb.some((x) => String(x.key).startsWith('key|')), JSON.stringify(st3.idb.map((x) => x.key)));
    await ctx3.close();
  }
  // Only a definite answer moves anything: a 5xx keeps serving.
  const ctx = await mkContext();
  const page = await ctx.newPage();
  await page.goto(site('moves'));
  await settle(page);
  await unlock(page, keys.basic.password);
  await ctl('configDown=1');
  await page.reload();
  const s2 = await settle(page);
  await ctl(RESET);
  row('T4c a 503 from publication.json keeps serving the app', s2 === 'app' && good(await report(page), 'v1'), s2);
  await ctx.close();
});

await guard('T5 publication.json is asked for rarely', async () => {
  await ctl(RESET);
  await ctl('pubMaxAge=300');
  const ctx = await mkContext();
  const page = await ctx.newPage();
  await page.goto(SANDBOX);
  await settle(page);
  await unlock(page, keys.basic.password);
  await hitsNow();
  for (let i = 0; i < 3; i++) {
    await page.reload();
    await settle(page);
  }
  const asks = (await hitsNow()).filter((h) => h.pub).length;
  await ctl(RESET);
  const ru = await page.evaluate(async () => (await navigator.serviceWorker.getRegistration()).updateViaCache);
  row('T5 with a gateway that says it is fresh for 5 minutes, three page loads ask for publication.json at most once; the worker registers with updateViaCache none', asks <= 1 && ru === 'none', `${asks} asks, updateViaCache ${ru}`);
  await ctx.close();
});

await guard('T6 forget on this device', async () => {
  await ctl(RESET);
  let ctx = await mkContext();
  let page = await ctx.newPage();
  await page.goto(SANDBOX);
  await settle(page);
  await unlock(page, keys.basic.password);
  const hasKey = async () => (await stores(page)).idb.some((r) => String(r.key).startsWith('key|'));
  const had = await hasKey();
  // A frame, a fetch and an image cannot do it.
  const frame = await page.evaluate(() => new Promise((res) => { const f = document.createElement('iframe'); f.src = '/_pa/lock'; f.onload = () => setTimeout(() => res(true), 500); document.body.appendChild(f); }));
  const viaFetch = await fetchIn(page, '/_pa/lock');
  const still = await page.evaluate(async () => (await (await fetch('config.json')).json()).marker).catch((e) => 'ERR ' + e.message);
  row('T6a a frame or a fetch of /_pa/lock forgets nothing (a 404); the app keeps working and the key stays', had && frame && viaFetch.status === 404 && still === 'v1' && (await hasKey()), `fetch ${viaFetch.status}, ${still}`);
  // Typed into the address bar (no referrer): asked first, nothing forgotten yet.
  await page.goto(site('basic', '/_pa/lock'));
  const askHead = await page.textContent('#pa-heading').catch(() => '');
  const keptAsked = await hasKey();
  row('T6b0 /_pa/lock typed into the address bar asks first ("Forget on this device?") and forgets nothing', askHead === 'Forget on this device?' && keptAsked, `${askHead} key kept ${keptAsked}`);
  // Its button is a same-origin navigation: that forgets.
  await page.click('a.pa-btn');
  const s = await settle(page);
  const gone = !(await hasKey());
  await page.reload();
  const s2 = await settle(page);
  row('T6b the button forgets the key on this device and shows the unlock screen, which stays locked', had && s.startsWith('modal') && gone && s2.startsWith('modal') && !page.url().includes('pa=locked'), `${s} ${s2} ${page.url()}`);
  // A page of this origin that links there (the unlock page's own control does) forgets at once.
  await unlock(page, keys.basic.password);
  await Promise.all([page.waitForNavigation({ waitUntil: 'load', timeout: 20000 }), page.evaluate(() => { location.href = '/_pa/lock'; })]);
  const s2b = await settle(page);
  row('T6b2 a navigation from a page of this origin forgets at once', s2b.startsWith('modal') && !(await hasKey()), s2b);
  // Another site cannot do it (security B1): a link, with or without a referrer.
  await unlock(page, keys.basic.password);
  const attack = async (rel) => {
    await ctx.route('http://evil.test/**', (r) => r.fulfill({ contentType: 'text/html', body: `<a id=x ${rel} href="${site('basic', '/_pa/lock')}">click</a><script>document.getElementById('x').click()</script>` }));
    await page.goto('http://evil.test/');
    await sleep(1500);
    const where = page.url();
    const body = await page.textContent('body').catch(() => '');
    await page.goto(site('basic'));
    const back = await settle(page);
    return { where, body: body.slice(0, 40), back, key: await hasKey() };
  };
  const evil = await attack('');
  row('T6d a link on another site to /_pa/lock is a 404 and the remembered key stays (poc_lock_csrf)', /Not found/.test(evil.body) && evil.back === 'app' && evil.key, JSON.stringify(evil));
  const evil2 = await attack('rel=noreferrer');
  row('T6d2 ...and a link that hides its referrer only reaches the question, never the forgetting', evil2.back === 'app' && evil2.key, JSON.stringify(evil2));
  await page.goto(site('basic', '/_pa/lock'));
  await page.click('a.pa-btn');
  const s2c = await settle(page);
  // The control on the unlock page, when a key is remembered but could not be opened (no network).
  await page.fill('#pa-password', keys.basic.password);
  await page.setChecked('#pa-remember', true);
  await page.click('#pa-submit');
  await settle(page, { not: s2c });
  await page.evaluate(async () => { for (const n of await caches.keys()) await caches.delete(n); });
  await unregisterFresh(page);
  await ctl('down=1');
  const t6 = performance.now();
  await page.reload();
  await settle(page, { ms: 20000 });
  if (process.env.PA_DEBUG) console.log('DBG6t', performance.now() - t6, JSON.stringify(await hitsNow()).slice(0, 600));
  const shown = await page.isVisible('#pa-forget');
  if (process.env.PA_DEBUG) console.log('DBG6c', await page.evaluate(() => [document.documentElement.dataset.paState, document.documentElement.dataset.paReason, document.getElementById('pa-forget-row').hidden, document.getElementById('pa-heading').textContent].join('|')));
  await ctl('down=0');
  await page.click('#pa-forget');
  const s3 = await settle(page);
  row('T6c the unlock page offers "Forget on this device" when a key is remembered but cannot be opened, and it works', shown && s3.startsWith('modal') && !(await hasKey()), `${shown} ${s3}`);
  await ctx.close();
});

await guard('T7 gateway upkeep', async () => {
  await ctl(RESET);
  const ctx = await mkContext();
  const page = await ctx.newPage();
  await page.goto(SANDBOX);
  await settle(page);
  await hitsNow();
  await unlock(page, keys.basic.password);
  const first = (await hitsNow()).filter((h) => h.info).length;
  await sleep(1500);
  await unregisterFresh(page);
  await hitsNow();
  await page.reload();
  await settle(page);
  await sleep(6500); // past the 5 s the old worker waited before asking again in the background
  const again = (await hitsNow()).filter((h) => h.info).length;
  row('T7a the first visit looks for the gateway; a worker that wakes uses the saved one without asking again (not even in the background)', first >= 1 && again === 0, `first visit ${first} probe(s), after a wake ${again}`);
  // The files below are not in the app's own pages, so each is a fresh read.
  const files = Object.keys(app.basic.paths);
  const t0 = performance.now();
  await ctl('fail=1&retryAfter=2');
  await fetchIn(page, 'notes.txt');
  const slowMs = performance.now() - t0;
  await ctl(RESET);
  const t1 = performance.now();
  await ctl('fail=1');
  await fetchIn(page, 'ünï/café.txt');
  const fastMs = performance.now() - t1;
  await ctl(RESET);
  row('T7b Retry-After is honoured (2 s asked for), and a plain 503 retries at the short default', slowMs >= 1800 && slowMs < 6000 && fastMs < 1500, `with Retry-After ${slowMs} ms, without ${fastMs} ms`);
  await hitsNow();
  await ctl('fail=60');
  const capped = await fetchIn(page, 'lead-space.html');
  const id = app.basic.paths['lead-space.html'].dataTxId.slice(0, 6);
  const tries = (await hitsNow()).filter((h) => h.raw === id).length;
  await ctl(RESET);
  row('T7c retries of one file are capped (one try and four retries), then it fails', capped.status >= 400 && tries <= 5 && tries >= 2, `${capped.status}, ${tries} reads`);
  const many = files.filter((f) => f.startsWith('uploader/')).concat(['docs/index.html', 'big.svg', 'bad-gzip.txt', 'tampered.js']);
  await hitsNow();
  const base0 = (await (await fetch(`http://localhost:${PORT}/_ctl/stats?reset=1`)).json()).active; // reads the gateway still counts as open from before
  await ctl('slow=40');
  const outs = await page.evaluate(async (fs) => (await Promise.all(fs.map((f) => fetch(f + '?x=' + Math.random()).then((r) => r.status + ':' + r.headers.get('x-private-app-serve')).catch(() => 'ERR')))), many);
  await ctl(RESET);
  const stats = await (await fetch(`http://localhost:${PORT}/_ctl/stats`)).json();
  const readHits = (await hitsNow()).filter((h) => h.raw);
  row('T7d at most 6 gateway reads at once, with more asked for', stats.peak - base0 <= 6 && stats.peak - base0 >= 2 && many.length >= 10, `peak ${stats.peak} over ${base0} already open, ${readHits.length} reads for ${new Set(readHits.map((h) => h.raw)).size} files, ranged ${readHits.filter((h) => h.range).length}, ${many.length} files, ${outs.join(' ')}`);
  void id;
  await ctx.close();
});

await guard('T10 a type with a leading space', async () => {
  await ctl(RESET);
  const ctx = await mkContext();
  const page = await ctx.newPage();
  await page.goto(SANDBOX);
  await settle(page);
  await unlock(page, keys.basic.password);
  const f = await fetchIn(page, 'lead-space.html');
  row('T10 a page whose type is " text/html" is a page for the shim too (served with it, as text/html)', f.status === 200 && /pa-need-key/.test(buf(f).toString()) && f.type === 'text/html; charset=utf-8', `${f.status} ${f.type}`);
  await ctx.close();
});


// ---------------------------------------------------------------------------
// The gateway upkeep, the shared pause, ranged reads and the one big file (final loader fixes).
// The worker's store, read and written from the page. Every failure (no store, an aborted transaction, a failed request) rejects, and the database is closed either way.
const idbPut = (page, k, v) =>
  page.evaluate(([k, v]) => new Promise((res, rej) => {
    const r = indexedDB.open('private-app');
    r.onerror = () => rej(r.error);
    r.onsuccess = () => {
      const db = r.result;
      try {
        const tx = db.transaction('kv', 'readwrite');
        if (v === undefined) tx.objectStore('kv').delete(k); else tx.objectStore('kv').put(v, k);
        tx.oncomplete = () => { db.close(); res(true); };
        tx.onerror = () => { db.close(); rej(tx.error); };
        tx.onabort = () => { db.close(); rej(tx.error || new Error('aborted')); };
      } catch (e) {
        db.close();
        rej(e);
      }
    };
  }), [k, v]);
const idbGet = (page, k) =>
  page.evaluate((k) => new Promise((res, rej) => {
    const r = indexedDB.open('private-app');
    r.onerror = () => rej(r.error);
    r.onsuccess = () => {
      const db = r.result;
      try {
        const q = db.transaction('kv').objectStore('kv').get(k);
        q.onsuccess = () => { db.close(); res(q.result); };
        q.onerror = () => { db.close(); rej(q.error); };
      } catch (e) {
        db.close();
        rej(e);
      }
    };
  }), k);
const rawHits = async () => (await hitsNow()).filter((h) => h.raw);

await guard('U1 the saved gateway', async () => {
  await ctl(RESET);
  const ctx = await mkContext();
  const page = await ctx.newPage();
  await page.goto(SANDBOX);
  await settle(page);
  await unlock(page, keys.basic.password);
  const saved = await idbGet(page, 'gateway|/');
  row('U1a the gateway is saved with the time it was confirmed', !!saved && saved.url === APEX && Math.abs(Date.now() - saved.at) < 60000, JSON.stringify(saved));
  // A saved gateway a day old is asked again, and only that one.
  await idbPut(page, 'gateway|/', { url: APEX, at: 0 });
  await unregisterFresh(page);
  await hitsNow();
  await page.reload();
  await settle(page);
  await sleep(6500);
  const h = await hitsNow();
  const after = await idbGet(page, 'gateway|/');
  row('U1b a saved gateway older than 24 h is asked again, once and only it, and its time is renewed', h.filter((x) => x.info).length === 1 && !!after && after.at > Date.now() - 60000, `${h.filter((x) => x.info).length} probe(s), at ${after && after.at}`);
  // A saved gateway that fails is looked for again, and the read still succeeds.
  await idbPut(page, 'gateway|/', { url: 'http://127.0.0.1:9', at: Date.now() });
  await unregisterFresh(page);
  await page.reload();
  await settle(page);
  await hitsNow();
  const r = await fetchIn(page, 'ünï/café.txt?u1c=' + Math.random());
  const healed = await idbGet(page, 'gateway|/');
  row('U1c a saved gateway that does not answer is replaced by the one found (parent of this host), and the file still loads', r.status === 200 && !!healed && healed.url === APEX, `${r.status} ${healed && healed.url}`);
  // No gateway answers as an ar.io node: the worker falls back to https://ardrive.net (routed here to the fixture gateway), and the failed probe is not repeated on every wake.
  // (The default gateway, https://ardrive.net, is not reachable from the harness and neither a browser route nor a request event sees a worker's fetches here, so what is checked is the probe: once on the first wake, none on the second, and a read that needs a gateway still ends in an error, not a hang.)
  await ctl('infoDown=1');
  await idbPut(page, 'gateway|/', undefined);
  await idbPut(page, 'probefail|/', undefined);
  const dropFiles = () => page.evaluate(async () => { // everything on the device but the sealed block (which the worker needs to stay open): a file read must go to a gateway
    const sealed = (await (await fetch('/publication.json', { cache: 'no-store' })).json()).sealed.txId;
    for (const n of await caches.keys()) { const c = await caches.open(n); for (const rq of await c.keys()) if (!rq.url.endsWith('/' + sealed)) await c.delete(rq); }
  });
  await dropFiles();
  await unregisterFresh(page);
  await hitsNow();
  await page.reload();
  await settle(page);
  const r1 = await fetchIn(page, 'ünï/café.txt?u1d=' + Math.random());
  const probes1 = (await hitsNow()).filter((x) => x.infoDown).length;
  await dropFiles();
  await unregisterFresh(page);
  await hitsNow();
  await page.reload();
  await settle(page);
  const r2 = await fetchIn(page, 'lead-space.html?u1d=' + Math.random());
  const probes2 = (await hitsNow()).filter((x) => x.infoDown).length;
  await ctl(RESET);
  row('U1d with no gateway confirmed, the first wake probes (once) and the second does not probe again, and a read that needs a gateway ends in an error, not a hang', probes1 === 1 && probes2 === 0 && r1.status >= 400 && r2.status >= 400, `${r1.status} ${r2.status}, probes ${probes1} then ${probes2}`);
  await ctx.close();
});

const FILES12 = Object.keys(app.basic.paths).filter((f) => f.startsWith('uploader/')).concat(['docs/index.html', 'big.svg', 'bad-gzip.txt', 'tampered.js', 'br-video.mp4']).slice(0, 12);
await guard('U2 one pause for all, and the app opens through it', async () => {
  await ctl(RESET);
  const flood = async (failure) => {
    const ctx = await mkContext();
    const page = await ctx.newPage();
    await page.goto(SANDBOX);
    await settle(page);
    await unlock(page, keys.basic.password);
    await sleep(2500);
    await rawHits();
    if (failure) await ctl(failure);
    const t0 = performance.now();
    const outs = await page.evaluate(async (fs) => await Promise.all(fs.map((f) => fetch(f + '?u2=' + Math.random()).then((r) => r.status).catch(() => 'ERR'))), FILES12);
    const ms = performance.now() - t0;
    const reads = (await rawHits()).length;
    await ctl(RESET);
    return { ctx, page, ms, reads, outs };
  };
  const base = await flood('');
  await base.ctx.close();
  const hit = await flood('failStatus=429&failFor=1.4');
  const { ctx, page, ms, reads, outs } = hit;
  const ok = outs.filter((x) => x === 200 || x === 206).length;
  row('U2a the gateway answers 429 for 1.4 s while 12 files are asked for: requests stay near the number of files, not files times retries', reads <= FILES12.length + 14 && ok >= base.outs.filter((x) => x === 200 || x === 206).length - 1, `${reads} reads for ${FILES12.length} files in ${ms} ms (${base.reads} reads, ${base.ms} ms with no failure), ${ok} ok of ${base.outs.filter((x) => x === 200 || x === 206).length}`);
  // Cold: nothing kept on the device, the worker new: the app opens through a 429 window.
  await page.evaluate(async () => { for (const n of await caches.keys()) await caches.delete(n); });
  await unregisterFresh(page);
  await rawHits();
  await ctl('failStatus=429&failFor=1.4');
  await page.reload();
  const s = await settle(page, { ms: 60000 });
  const rep = s === 'app' ? await report(page) : null;
  const reads2 = await rawHits();
  await ctl(RESET);
  row('U2b the app still opens when the gateway answers 429 for 1.4 s at the start, with few requests', s === 'app' && good(rep, 'v1') && reads2.length <= 40, `${s}, ${reads2.length} reads`);
  await ctx.close();
});

await guard('U3 ranged reads are bounded', async () => {
  await ctl(RESET);
  const ctx = await mkContext();
  const page = await ctx.newPage();
  await page.goto(SANDBOX);
  await settle(page);
  await unlock(page, keys.basic.password);
  await sleep(3000); // the app's own media elements read first
  await rawHits();
  const longWav = buildWav(60);
  const CH = 2 * 1024 * 1024;
  // A seek far into the file: the tail of it, asked for open-ended, then a middle range, then the whole file.
  const tail = await fetchIn(page, 'media/long.wav', { headers: { Range: `bytes=${longWav.length - 300000}-` } });
  const mid = await fetchIn(page, 'media/long.wav', { headers: { Range: 'bytes=3000001-3000100' } });
  const gWhole = await fetchIn(page, 'media/big.wav?u3=' + Math.random());
  const longWhole = await fetchIn(page, 'media/long.wav?u3=' + Math.random());
  const reads = (await rawHits()).filter((h) => h.range);
  const spans = reads.map((h) => { const m = /^bytes=(\d+)-(\d+)$/.exec(h.range); return m ? [Number(m[1]), Number(m[2])] : null; });
  const longest = Math.max(...spans.map((x) => (x ? x[1] - x[0] + 1 : Infinity)));
  const ENDS = new Set([longWav.length - 1, buildWav(34).length - 1, 3000100]); // where a read may end off a piece boundary: the end of a file, or of the range asked for
  const aligned = spans.every((x) => x && x[0] % 16 === 0 && ((x[1] + 1) % CH === 0 || ENDS.has(x[1])));
  row('U3a seeking in a long file reads from the gateway in pieces of at most 2 MiB, aligned to 16 bytes and to the piece, never "to the end"', reads.length >= 4 && longest <= CH && aligned, `${reads.length} ranged reads, longest ${longest} bytes, aligned ${aligned}: ${reads.map((h) => h.range).slice(0, 5).join(' ')}`);
  row('U3b ...and every byte is still exact (a tail, a middle range, two whole files)', tail.status === 206 && buf(tail).equals(longWav.subarray(longWav.length - 300000)) && buf(mid).equals(longWav.subarray(3000001, 3000101)) && buf(longWhole).equals(longWav) && buf(gWhole).equals(buildWav(34)), `${tail.status} ${mid.status} ${longWhole.status} ${gWhole.status}`);
  await ctx.close();
});

await guard('U4 a large file that is read in ranges is fetched once', async () => {
  await ctl(RESET);
  const ctx = await mkContext();
  const page = await ctx.newPage();
  await page.goto(SANDBOX);
  await settle(page);
  await unlock(page, keys.basic.password);
  const ent = app.basic.paths['data/large.bin'];
  const id = ent.dataTxId.slice(0, 6);
  const want = ramp(12 * 1024 * 1024);
  await hitsNow();
  const a = await fetchIn(page, 'data/large.bin', { headers: { Range: 'bytes=0-99' } });
  const b = await fetchIn(page, 'data/large.bin', { headers: { Range: 'bytes=5000000-5000099' } });
  const c = await fetchIn(page, 'data/large.bin', { headers: { Range: 'bytes=12582000-' } });
  const reads = (await hitsNow()).filter((h) => h.raw === id).length;
  row('U4 three ranges of a 12 MiB file (GCM, not media) cost one read of the gateway, and are exact', a.status === 206 && b.status === 206 && c.status === 206 && buf(a).equals(want.subarray(0, 100)) && buf(b).equals(want.subarray(5000000, 5000100)) && buf(c).equals(want.subarray(12582000)) && reads === 1, `${reads} read(s)`);
  await ctx.close();
});

await guard('U5 the cache is pruned when the name moves', async () => {
  await ctl(RESET);
  await point('moves', 'basic');
  const ctx = await mkContext();
  const page = await ctx.newPage();
  await page.goto(site('moves'));
  await settle(page);
  await unlock(page, keys.basic.password);
  const names = () => page.evaluate(async () => Object.fromEntries(await Promise.all((await caches.keys()).map(async (n) => [n, (await (await caches.open(n)).keys()).map((r) => r.url.split('/').pop())]))));
  // A stale entry, as an earlier version would have left it.
  await page.evaluate(async () => {
    for (const n of await caches.keys()) await (await caches.open(n)).put(new URL('/_pa/ct/' + 'Z'.repeat(43), location.href).href, new Response(new Uint8Array(32)));
  });
  const before = await names();
  // Ciphertext both versions name: what pruning must keep.
  const idsOf = (v) => new Set(Object.values(app[v].paths).map((e) => e.dataTxId));
  const inBoth = new Set([...idsOf('basic')].filter((id) => idsOf('basic-v3').has(id)));
  const keptBefore = Object.values(before).flat().filter((x) => inBoth.has(x));
  await point('moves', 'basic-v3');
  await page.reload();
  const opened = await settle(page);
  const stale = (o) => Object.values(o).flat().filter((x) => x === 'Z'.repeat(43)).length;
  let after = await names();
  for (let i = 0; i < 16 && stale(after) > 0; i++) { // the worker prunes in the background, after the new version is open
    await sleep(500);
    after = await names();
  }
  const keptAfter = new Set(Object.values(after).flat());
  await point('moves', 'basic');
  row('U5 after the name moves to a new version (which opens), cached ciphertext the new block does not name is deleted and what both versions name stays', opened === 'app' && stale(before) >= 1 && stale(after) === 0 && keptBefore.length > 0 && keptBefore.every((x) => keptAfter.has(x)), `${opened}; ${stale(before)} stale before, ${stale(after)} after; ${keptBefore.length} shared kept before, ${keptBefore.filter((x) => keptAfter.has(x)).length} after`);
  await ctx.close();
});

await guard('U6 locked, publication.json is not asked for on every request', async () => {
  await ctl(RESET);
  const ctx = await mkContext();
  const page = await ctx.newPage();
  await page.goto(SANDBOX);
  await settle(page); // locked: the unlock page
  await hitsNow();
  await page.evaluate(async () => { for (let i = 0; i < 12; i++) await fetch('config.json?u6=' + i).catch(() => 0); });
  const n = (await hitsNow()).filter((h) => h.pub).length;
  row('U6 twelve requests of a locked page ask for publication.json at most twice', n <= 2, `${n} asked`);
  await ctx.close();
});

await guard('U7 a failed page is a styled page', async () => {
  await ctl(RESET);
  const ctx = await mkContext();
  const page = await ctx.newPage();
  await page.goto(SANDBOX);
  await settle(page);
  await unlock(page, keys.basic.password);
  await page.evaluate(async () => { for (const n of await caches.keys()) await caches.delete(n); });
  await ctl('down=1');
  const resp = await page.goto(site('basic', '/lead-space.html'), { waitUntil: 'domcontentloaded' }).catch((e) => null);
  const heading = await page.textContent('#pa-heading').catch(() => '');
  const btn = await page.textContent('#pa-reload').catch(() => '');
  const sheet = await page.evaluate(() => (document.querySelector('.pa-col') && document.querySelector('.pa-mark') ? 'styled' : '')).catch(() => '');
  row('U7 a page that cannot be loaded says so in the unlock page style, with a Try again button', /Couldn.t load this page/.test(heading) && btn === 'Try again' && sheet === 'styled', `${resp && resp.status()} "${heading}" "${btn}" ${sheet}`);
  const sub = await fetchIn(page, 'ünï/café.txt?u7b=' + Math.random()).catch(() => ({ status: 0 }));
  await ctl(RESET);
  row('U7b ...and a file the page asks for keeps a plain status (text/plain, not the styled page)', sub.status === 0 || (sub.status >= 400 && /^text\/plain/.test(sub.type || '')), `${sub.status} ${sub.type}`);
  await ctx.close();
});

await guard('U8 a gateway that stalls, and one that fails hard', async () => {
  await ctl(RESET);
  const ctx = await mkContext();
  const page = await ctx.newPage();
  await page.goto(SANDBOX);
  await settle(page);
  await unlock(page, keys.basic.password);
  await sleep(1500);
  // A read that never answers is given up after about 30 s and tried again, and the rest are not held.
  await ctl('stall=1');
  const t0 = performance.now();
  const first = fetchIn(page, 'ünï/café.txt?u8=' + Math.random()).catch(() => ({ status: 0 }));
  await sleep(1000);
  const other = await Promise.race([fetchIn(page, 'assets/bg.png?u8=' + Math.random()), sleep(15000).then(() => null)]);
  const r1 = await first;
  const ms = performance.now() - t0;
  row('U8a a read with no answer is given up after 30 s and retried (the file loads), while another read is not held', r1.status === 200 && ms >= 20000 && ms < 60000 && other && other.status === 200, `${r1.status} after ${ms} ms; other ${other && other.status}`);
  // A body that goes quiet is given up after about 20 s and resumed.
  await ctl('stall=2');
  const t1 = performance.now();
  const w = await fetchIn(page, 'media/big.wav?u8=' + Math.random()).catch(() => ({ status: 0, bytes: [] }));
  const ms2 = performance.now() - t1;
  row('U8b a body that stalls for 20 s is given up and resumed: the file is exact', w.status === 200 && buf(w).equals(buildWav(34)) && ms2 >= 18000 && ms2 < 55000, `${w.status} ${ms2} ms`);
  // A gateway that answers 502 to everything: all the files together cost a bounded number of reads, not five each.
  await rawHits();
  await ctl('failStatus=502&fail=100000');
  const files = Object.keys(app.basic.paths).filter((f) => f.startsWith('uploader/')).concat(['docs/index.html', 'big.svg', 'tampered.js', 'br-video.mp4', 'data/large.bin', 'media/clip.webm']).slice(0, 12);
  const outs = await page.evaluate(async (fs) => await Promise.all(fs.map((f) => fetch(f + '?u9=' + Math.random()).then((r) => r.status).catch(() => 'ERR'))), files);
  const reads = (await rawHits()).length;
  await ctl(RESET);
  row('U9 a gateway answering 502 to everything: ' + files.length + ' files cost a bounded number of reads (one pause, one trial), and most fail (what is already on the device still loads)', reads <= 30 && outs.filter((x) => x === 'ERR' || x >= 500).length >= 8, `${reads} reads (5 each would be ${files.length * 5}), statuses ${outs.join(' ')}`);
  await ctx.close();
});

await guard('U10 a replaced trial does not release the replacement\'s waiters', async () => {
  await ctl(RESET);
  const ctx = await mkContext();
  const page = await ctx.newPage();
  await page.goto(SANDBOX);
  await settle(page);
  await unlock(page, keys.basic.password);
  await sleep(2500);
  const [a, b, c, d] = FILES12;
  // One 503 puts the worker in recovery; the trial read that follows never answers (20 s: replaced; 30 s: given up), and its replacement is answered 503 after 25 s (at 45 s).
  await ctl('failStatus=503&fail=1&stallCount=1&hold503=1&holdMs=25000');
  const t0 = performance.now();
  const timed = (f) => page.evaluate(async (f) => { const t0 = performance.now(); return fetch(f + '?u10=' + Math.random()).then((r) => [r.status, Math.round(performance.now() - t0)]).catch(() => ['ERR', Math.round(performance.now() - t0)]); }, f);
  const first = timed(a);
  await sleep(1200);
  const waiters = await Promise.all([b, c, d].map(timed));
  await first;
  await ctl(RESET);
  const ms = Math.min(...waiters.map((w) => w[1]));
  row('U10 files waiting on a replacement trial keep waiting for it (the first trial ending at 30 s does not release them before the replacement answers at 45 s), and then load', waiters.every((w) => w[0] === 200) && ms >= 30000, waiters.map((w) => w.join('@')).join(' '));
  await ctx.close();
});

await guard('U11 a late success from a replaced trial does not open the gate', async () => {
  await ctl(RESET);
  const ctx = await mkContext();
  const page = await ctx.newPage();
  await page.goto(SANDBOX);
  await settle(page);
  await unlock(page, keys.basic.password);
  for (let quiet = 0; quiet < 12;) { // the app's own reads must be over, or they would take the failures meant for the files below
    await sleep(500);
    quiet = (await rawHits()).length ? 0 : quiet + 1;
  }
  const [a, b] = ['lead-space.html', 'ünï/café.txt']; // different bytes, so one read cannot serve both
  const e = 'tampered.js'; // never kept on the device (it fails its check), so it always asks the gateway
  // One 503, then the trial answers 200 after 25 s (replaced at 20 s); the replacement never answers (given up at 50 s).
  await ctl('failStatus=503&fail=1&holdOk=1&holdMs=25000&stallCount=1');
  const timed = (f) => page.evaluate(async (f) => { const t0 = performance.now(); return fetch(f + '?u11=' + Math.random()).then((r) => [r.status, Math.round(performance.now() - t0)]).catch(() => ['ERR', Math.round(performance.now() - t0)]); }, f);
  const first = timed(a);
  await sleep(1200);
  const second = timed(b);
  const flagsNow = await (await ctl('')).json();
  await sleep(27000); // the late success has come in by now
  const late = await timed(e);
  const [aDone, bDone] = await Promise.all([first, second]);
  await ctl(RESET);
  // The held 200 must have reached the worker while the replacement trial was in flight: after the 20 s the first trial is replaced, and before the replacement ended.
  const lateSuccess = aDone[0] === 200 && aDone[1] >= 20500 && aDone[1] < 1200 + bDone[1];
  row('U11 the expired trial answered 200 late, during the replacement trial, and a file asked for after that still waits for the replacement', lateSuccess && late[1] >= 6000, `held 200 at ${aDone[0]}@${aDone[1]} ms, replacement ended at ${1200 + bDone[1]} ms; waited ${late[1]} ms, status ${late[0]}; at 1.2 s fail ${flagsNow.fail} holdOk ${flagsNow.holdOk} stallCount ${flagsNow.stallCount}`);
  await ctx.close();
});

await guard('U12 the old publication\'s cache goes when a name moved while locked and the visitor then unlocks', async () => {
  await ctl(RESET);
  await point('moves', 'basic');
  const ctx = await mkContext();
  const page = await ctx.newPage();
  await page.goto(site('moves'));
  await settle(page);
  await unlock(page, keys.basic.password, false);
  const names = () => page.evaluate(async () => (await caches.keys()).filter((n) => n.startsWith('private-app-ct-1|')));
  const before = await names();
  await page.goto(site('moves', '/_pa/lock'));
  await page.click('a.pa-btn');
  await settle(page);
  await point('moves', 'basic-v2');
  await page.reload();
  await settle(page);
  const wrong = await unlock(page, 'A'.repeat(43), false); // a key-shaped wrong answer reaches the worker, which opens the new block and refuses it: that must not move the cache name
  const between = await names(); // the first publication's cache is still there after the refused attempt
  const s = await unlock(page, keys['basic-v2'].password, false);
  const after = await names();
  await point('moves', 'basic');
  row('U12 after a wrong password and then the right one on the moved name, the first publication\'s cache is deleted', wrong.startsWith('modal') && between.includes(before[0]) && s === 'app' && before.length === 1 && after.length === 1 && after[0] !== before[0], `${wrong} ${s} ${before} -> ${between} -> ${after}`);
  await ctx.close();
});

await guard('U13 a stalled body counts against the gateway, and only consecutive stalls exclude it', async () => {
  await ctl(RESET);
  const ctx = await mkContext();
  const page = await ctx.newPage();
  await page.goto(SANDBOX);
  await settle(page);
  await unlock(page, keys.basic.password);
  for (let quiet = 0; quiet < 12;) {
    await sleep(500);
    quiet = (await rawHits()).length ? 0 : quiet + 1;
  }
  const failsOf = () => page.evaluate(() => new Promise((res) => { const ch = new MessageChannel(); ch.port1.onmessage = (e) => res(e.data.fails); navigator.serviceWorker.controller.postMessage({ t: 'status' }, [ch.port2]); }));
  const get = (f) => fetchIn(page, f + '?u13=' + Math.random()).catch(() => ({ status: 0, bytes: [] }));
  // The counts live in the worker's memory, and Firefox ends a worker that has had no event for about 30 s (a stalled body is one long wait): a status ask every 4 s keeps this one, and what it counted, alive.
  const keep = setInterval(() => { failsOf().catch(() => {}); }, 4000);
  try {
  // One stalled body, then a good read, then another stalled body: not consecutive.
  await ctl('bodyStalls=1');
  const w1 = await get('media/big.wav');
  const good = await get('media/long.wav');
  await ctl('bodyStalls=1');
  const w2 = await get('media/big.wav');
  const f1 = await failsOf();
  row('U13a a stalled body is a failure (class:reason "net:stall"), and stalls with a good read between are not "gateway-out"', f1.filter((x) => x === 'net:stall').length >= 2 && !f1.includes('net:gateway-out') && w1.status === 200 && good.status === 200 && w2.status === 200, JSON.stringify(f1));
  // A range read of one piece that stalls and then completes (it ends when the bytes owed are in, not when the body ends) is a delivery too: a later stall is not "consecutive".
  const rangeGet = () => fetchIn(page, 'media/big.wav?u13c=' + Math.random(), { headers: { Range: 'bytes=0-111' } }).catch(() => ({ status: 0, bytes: [] })); // 112 bytes: whole cipher blocks, so the last read ends the range with no wait for the end of the body
  const stallsIn = (f) => f.filter((x) => x === 'net:stall').length;
  const s0 = stallsIn(await failsOf());
  await ctl('bodyStalls=1');
  const c1 = await rangeGet();
  const s1 = stallsIn(await failsOf());
  await ctl('bodyStalls=1');
  const c2 = await rangeGet();
  const f3 = await failsOf();
  row('U13c a one-piece range read that completes after a stall resets the count: two such stalls apart (each reached the body reader and was counted) do not exclude the gateway', c1.status === 206 && c2.status === 206 && c1.bytes.length === 112 && c2.bytes.length === 112 && s1 === s0 + 1 && stallsIn(f3) === s0 + 2 && !f3.includes('net:gateway-out'), `stalls ${s0} -> ${s1} -> ${stallsIn(f3)}; ${JSON.stringify(f3.filter((x) => x !== 'net:stall'))}`);
  // Two stalls with nothing delivered between them exclude the gateway (both bodies stall at once).
  await ctl('bodyStalls=2');
  const both = await Promise.all([get('media/big.wav'), get('media/long.wav')]);
  const f2 = await failsOf();
  await ctl(RESET);
  row('U13b two stalled bodies in a row exclude the gateway ("net:gateway-out"; the reads that follow go to the default gateway, which the harness cannot reach)', f2.includes('net:gateway-out') && both.length === 2, JSON.stringify(f2));
  } finally {
    clearInterval(keep); // also when a step above threw: nothing keeps the harness running
  }
  await ctx.close();
});

await guard('U14 the status answer does not wait for a gateway that is down', async () => {
  await ctl(RESET);
  const ctx = await mkContext();
  const page = await ctx.newPage();
  await page.goto(SANDBOX);
  await settle(page);
  await unlock(page, keys.basic.password, true);
  await page.evaluate(async () => { for (const n of await caches.keys()) await caches.delete(n); });
  await unregisterFresh(page);
  // The sealed block cannot be read and the gateway says to wait 10 s on every try: opening the remembered key takes far longer than the page waits for the worker.
  await ctl('down=1&retryAfter=10');
  const t0 = performance.now();
  await page.reload();
  const st = await settle(page, { ms: 40000 });
  const took = Math.round(performance.now() - t0);
  const shown = await page.isVisible('#pa-forget').catch(() => false);
  await ctl(RESET);
  row('U14 a remembered key that cannot be opened (gateway down, slow to recover): the page shows the password screen with "Forget on this device" and does not call it a network failure', st.startsWith('modal') && shown, `${st} forget ${shown} after ${took} ms`);
  await ctx.close();
});

await guard('U15 Copy forget link', async () => {
  await ctl(RESET);
  const ctx = await mkContext();
  const page = await ctx.newPage();
  await page.addInitScript(STUB);
  await page.goto(SANDBOX);
  await settle(page);
  const shownOff = (await page.isVisible('#pa-remember-hint')) || (await page.isVisible('#pa-forget-link'));
  await page.setChecked('#pa-remember', true);
  const shownOn = (await page.isVisible('#pa-remember-hint')) && (await page.isVisible('#pa-forget-link'));
  const hintText = await page.textContent('#pa-remember-hint');
  await page.click('#pa-forget-link');
  const copied = await page.evaluate(() => window.__copied);
  const label = await page.textContent('#pa-forget-link');
  await page.setChecked('#pa-remember', false);
  const hiddenAgain = !(await page.isVisible('#pa-remember-hint')) && !(await page.isVisible('#pa-forget-link'));
  row('U15a the hint and "Copy forget link" show only while "Remember on this device" is ticked', !shownOff && shownOn && hiddenAgain && hintText === 'Anyone using this browser can open it.', `${shownOff} ${shownOn} ${hiddenAgain} "${hintText}"`);
  row('U15b "Copy forget link" copies the lock address under the app base and says Copied', copied === site('basic', '/_pa/lock') && label === 'Copied', `${copied} "${label}"`);
  const s = await unlock(page, keys.basic.password, true);
  const hadKey = (await stores(page)).idb.some((x) => String(x.key).startsWith('key|'));
  await page.goto(copied);
  const ask = await page.textContent('#pa-heading').catch(() => '');
  await page.click('a.pa-btn');
  const after = await settle(page);
  const gone = !(await stores(page)).idb.some((x) => String(x.key).startsWith('key|'));
  row('U15c opening the copied address asks first, and pressing Forget removes the remembered key', s === 'app' && hadKey && ask === 'Forget on this device?' && after.startsWith('modal') && gone, `${s} key ${hadKey}; "${ask}"; ${after}; gone ${gone}`);
  await ctx.close();
});

await guard('X sandbox subdomain', async () => {
  await ctl(RESET);
  const SB_TX = 'pRQ4er2E3FpW1gnLSqibGJhdwHeyNbiEBNVOPWWCRac';
  const SB_LABEL = 'uukdq6v5qtofuvwwbhfuvke3dcmf3qdxwi23rbae2vhd2zmciwtq';
  const sb = (p = '/') => site(SB_LABEL, `/${SB_TX}/` + p.replace(/^\//, ''));
  let ctx = await mkContext();
  let page = await ctx.newPage();
  await hitsNow();
  await page.addInitScript(STUB);
  await page.goto(sb());
  await settle(page);
  const f = await page.evaluate(() => ({ shared: window.__paShared, base: window.__paBase }));
  const offered = await page.isVisible('#pa-remember');
  await page.setChecked('#pa-remember', true);
  await page.click('#pa-forget-link');
  const hint = await page.evaluate(() => window.__copied); // what "Copy forget link" copied
  const rootMisses = (await hitsNow()).filter((h) => h.rootMiss).map((h) => h.rootMiss); // the first load
  const s = await unlock(page, keys.basic.password, true);
  const st = s === 'app' ? await stores(page) : { idb: [] };
  row('X1 a path-form link on the transaction\'s sandbox subdomain is an isolated origin: the remember choice is offered, and a ticked key is remembered (as a CryptoKey)', f.shared === false && f.base === `/${SB_TX}/` && offered && s === 'app' && st.idb.some((r) => String(r.key).startsWith('key|') && r.crypto && r.extractable === false), `${JSON.stringify(f)} offered ${offered} ${s}`);
  await page.reload();
  await settle(page);
  rootMisses.push(...(await hitsNow()).filter((h) => h.rootMiss).map((h) => h.rootMiss)); // and through the unlock and the reload
  row('X1c under a path prefix nothing is asked of the origin root (no root /_pa/loader.js), and "Copy forget link" copies the lock address under the app base', rootMisses.length === 0 && hint === sb('_pa/lock'), JSON.stringify(rootMisses) + ' ' + hint);
  row('X1b ...and it opens again with no form', (await settle(page)) === 'app');
  await ctx.close();
  ctx = await mkContext();
  page = await ctx.newPage();
  await page.goto(sb('#k=' + keys.basic.publicationKey));
  const link = await settle(page);
  row('X2 a link with the key on the sandbox shows the remember choice (it does not open at once)', link === 'link' && (await page.isVisible('#pa-remember')), link);
  await ctx.close();
  ctx = await mkContext();
  page = await ctx.newPage();
  await page.goto(`${APEX}/${SB_TX}/#k=` + keys.basic.publicationKey);
  const via = await settle(page);
  row('X3 the gateway\'s own path-form link redirects to the sandbox subdomain and lands on the choice, key kept', via === 'link' && new URL(page.url()).host.startsWith(SB_LABEL) && page.url().includes('#k='), `${via} ${new URL(page.url()).host.slice(0, 20)}`);
  await ctx.close();
});

await finish();

// ---------------------------------------------------------------------------
function buildWav(seconds) {
  const rate = 44100;
  const n = rate * seconds;
  const d = Buffer.alloc(44 + n * 2);
  d.write('RIFF', 0);
  d.writeUInt32LE(36 + n * 2, 4);
  d.write('WAVEfmt ', 8);
  d.writeUInt32LE(16, 16);
  d.writeUInt16LE(1, 20);
  d.writeUInt16LE(1, 22);
  d.writeUInt32LE(rate, 24);
  d.writeUInt32LE(rate * 2, 28);
  d.writeUInt16LE(2, 32);
  d.writeUInt16LE(16, 34);
  d.write('data', 36);
  d.writeUInt32LE(n * 2, 40);
  for (let i = 0; i < n; i++) d.writeInt16LE(Math.round(8000 * Math.sin(i / 20) + ((i * 7919) % 1000)), 44 + i * 2);
  return d;
}
function bigSvgOf() {
  const head = '<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64">';
  const rect = '<rect x="1" y="1" width="2" height="2" fill="#0c2238"/>\n';
  return Buffer.from(head + rect.repeat(Math.ceil((3 * 1024 * 1024) / rect.length)) + '</svg>');
}
function pngOf() {
  // The fixture's logo, read back from the data route's source of truth: rebuilt the same way.
  const zlib = createRequire(import.meta.url)('node:zlib');
  const png = (w, h, rgb) => {
    const chunk = (t, d) => {
      const len = Buffer.alloc(4);
      len.writeUInt32BE(d.length);
      const td = Buffer.concat([Buffer.from(t), d]);
      const crc = Buffer.alloc(4);
      crc.writeUInt32BE(zlib.crc32(td));
      return Buffer.concat([len, td, crc]);
    };
    const ihdr = Buffer.alloc(13);
    ihdr.writeUInt32BE(w, 0);
    ihdr.writeUInt32BE(h, 4);
    ihdr[8] = 8;
    ihdr[9] = 2;
    const rw = Buffer.concat([Buffer.from([0]), Buffer.alloc(w * 3).map((_, i) => rgb[i % 3])]);
    return Buffer.concat([Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]), chunk('IHDR', ihdr), chunk('IDAT', zlib.deflateSync(Buffer.concat(Array(h).fill(rw)))), chunk('IEND', Buffer.alloc(0))]);
  };
  return png(48, 48, [200, 30, 60]);
}

async function finish() {
  if (browser) await browser.close().catch(() => {});
  stopGateway();
  const out = path.join(WORK, `pa4b-results-${name}-${mode}.json`);
  fs.writeFileSync(out, JSON.stringify({ browser: browser ? browser.version() : name, rows }, null, 1));
  const n = (v) => rows.filter((r) => r.ok === v).length;
  console.log(`== ${name} ${mode}: ${n(true)} pass, ${n(false)} fail, ${n(null)} notes -> ${out}`);
  process.exit(n(false) ? 1 : 0);
}
