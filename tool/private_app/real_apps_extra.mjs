// Uses a few real apps after unlocking: the docs search (an 8+ MiB file behind
// /api/search), clicking through links, the console's client-side routing, the PDF.
//   PA_TLS=<dir> PA_PORT=8200 node tool/private_app/real_apps_extra.mjs <chromium|firefox> <fixtureDir> <apps.json>
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import { createRequire } from 'node:module';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
const here = path.dirname(fileURLToPath(import.meta.url));
const home = os.homedir();
const pw = createRequire(path.join(home, 'src/ardrive-web/tool/web_e2e/node_modules/x.js'))('playwright-core');
const [bn, fixArg, appsArg] = process.argv.slice(2);
const FIX = path.resolve(fixArg), PORT = Number(process.env.PA_PORT || 8200);
if (PORT < 8200 || PORT > 8399) throw new Error('use ports 8200-8399');
process.env.NODE_TLS_REJECT_UNAUTHORIZED = '0';
const keys = JSON.parse(fs.readFileSync(path.join(FIX, 'keys.json'), 'utf8'));
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const gw = spawn(process.execPath, [path.join(here, 'gateway.mjs'), FIX, String(PORT)], { stdio: ['ignore', 'inherit', 'inherit'] });
console.log('pid', gw.pid);
process.on('exit', () => gw.kill('SIGTERM'));
await sleep(1200);
const exe = bn === 'firefox' ? (() => { const d = path.join(home, '.cache/ms-playwright'); const f = fs.readdirSync(d).filter((x) => x.startsWith('firefox-')).sort().pop(); return path.join(d, f, 'firefox/firefox'); })() : path.join(home, '.cache/ms-playwright/chromium-1254/chrome-linux-arm64/chrome');
const browser = await (bn === 'firefox' ? pw.firefox : pw.chromium).launch({ executablePath: exe, headless: true,
  ...(bn === 'firefox' ? { firefoxUserPrefs: { 'network.proxy.type': 1, 'network.proxy.http': '127.0.0.1', 'network.proxy.http_port': 1, 'network.proxy.ssl': '127.0.0.1', 'network.proxy.ssl_port': 1, 'network.proxy.no_proxies_on': 'localhost, 127.0.0.1, .localhost', 'network.proxy.allow_hijacking_localhost': false } }
    : { args: ['--no-sandbox', '--ignore-certificate-errors', '--proxy-server=http://127.0.0.1:1', '--proxy-bypass-list=*.localhost;localhost;127.0.0.1'] }) });
const SITE = (n, p = '/') => `https://${n}.gw.localhost:${PORT}${p}`;
const open = async (n, p = '/') => {
  const ctx = await browser.newContext({ ignoreHTTPSErrors: true, viewport: { width: 1280, height: 800 }, acceptDownloads: true });
  await ctx.route((u) => !/localhost/.test(u.hostname), (r) => r.abort());
  const page = await ctx.newPage();
  const errs = [];
  page.on('pageerror', (e) => errs.push(String(e.message).slice(0, 120)));
  await page.goto(SITE(n, p));
  await page.waitForSelector('#pa-password', { timeout: 30000 });
  await page.fill('#pa-password', keys[n].password);
  await page.click('#pa-submit');
  await page.waitForFunction(() => !document.documentElement.dataset.paState && document.readyState === 'complete', null, { timeout: 90000 });
  await sleep(1500);
  return { ctx, page, errs };
};
const out = {};
const t = async (name, fn) => { try { out[name] = await fn(); } catch (e) { out[name] = 'FAIL ' + String(e.message).split('\n')[0].slice(0, 200); } console.log(bn, name, JSON.stringify(out[name])); };

await t('docs search', async () => {
  const { ctx, page, errs } = await open('docs');
  const reqs = [];
  page.on('response', (r) => { if (/api\/search/.test(r.url())) reqs.push(r.status() + ' ' + (r.headers()['content-length'] || '?')); });
  await page.keyboard.press('Control+k'); await sleep(500);
  const input = page.locator('input[placeholder*="Search" i], [role=combobox], input[type=search], input').first();
  await input.fill('gateway'); await sleep(6000);
  const n = (await page.locator('[role=dialog]').first().innerText().catch(() => '')).length + ' chars, highlighted: ' + (await page.locator('[role=dialog] mark').count());
  await page.screenshot({ path: path.join(process.env.PA_OUT || '.', `docs-search-${bn}.png`) });
  await ctx.close();
  return { results: n, searchReq: reqs, errs };
});
await t('docs click through', async () => {
  const { ctx, page } = await open('docs');
  await page.click('text=What is Arweave?'); await sleep(2500);
  const a = page.url() + ' | ' + (await page.title());
  await page.goBack(); await sleep(1500);
  await ctx.close();
  return a;
});
await t('mpa click links + pdf', async () => {
  const { ctx, page } = await open('mpa', '/index.html');
  await page.click('nav a[href="about.html"]'); await sleep(800);
  const about = await page.title();
  await page.click('a[href="missing-page.html"]'); await sleep(800);
  const missing = await page.locator('body').innerText();
  const x = await page.evaluate(async () => {
    const r = await fetch('/media/fixture.pdf'); const b = new Uint8Array(await r.arrayBuffer());
    const rr = await fetch('/media/clip.webm', { headers: { Range: 'bytes=100-199' } });
    return { pdf: { status: r.status, type: r.headers.get('content-type'), head: String.fromCharCode(...b.slice(0, 8)) }, rangeStatus: rr.status, rangeLen: (await rr.arrayBuffer()).byteLength, cr: rr.headers.get('content-range') };
  });
  await ctx.close();
  return { about, missing: missing.slice(0, 40), ...x };
});
await t('console client routing', async () => {
  const { ctx, page } = await open('console');
  await page.goto(SITE('console', '/pricing')); await sleep(3000);
  const a = (await page.locator('body').innerText()).slice(0, 80).replace(/\s+/g, ' ');
  await page.goBack(); await sleep(1500);
  await page.reload(); await sleep(3000);
  const b = page.url();
  await ctx.close();
  return { pricing: a, afterBackReload: b };
});
await t('portal route', async () => {
  const { ctx, page } = await open('portal');
  await page.click('text=Gateways').catch(() => null); await sleep(2500);
  const u = page.url(); await page.goBack(); await sleep(1000); await ctx.close();
  return u;
});
fs.writeFileSync(path.join(process.env.PA_OUT || '.', `extra-${bn}.json`), JSON.stringify(out, null, 1));
await browser.close();
process.exit(0);
