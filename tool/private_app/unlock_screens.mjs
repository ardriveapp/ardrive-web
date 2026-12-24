// Screenshots and checks of the unlock screens (PR4c), in a real browser.
//
//   node tool/private_app/unlock_screens.mjs
//
// Environment: PA_PORT (8200-8399, default 8310), PA_WORK, PA_SHOTS (default
// ~/work/private-apps/pa4c-shots), PA_PLAYWRIGHT, PA_CHROMIUM.
//
// Saves every state in dark and light at 360 px and desktop, then checks:
// no request leaves the stand-in gateway, Enter submits, the focus order, the
// field's autocomplete, the error is announced, and an accessibility snapshot
// of each state (written next to the screenshots).

import { spawn } from 'node:child_process';
import fs from 'node:fs';
import { createRequire } from 'node:module';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { buildFixture } from './build_fixture.mjs';

const here = path.dirname(fileURLToPath(import.meta.url));
const repo = path.resolve(here, '../..');
const home = os.homedir();
const pw = (() => {
  for (const dir of [process.env.PA_PLAYWRIGHT, path.join(repo, 'tool/web_e2e/node_modules'), path.join(home, 'src/ardrive-web/tool/web_e2e/node_modules')].filter(Boolean)) {
    try {
      return createRequire(path.join(dir, 'x.js'))('playwright-core');
    } catch (e) { /* next */ }
  }
  throw new Error('playwright-core not found; set PA_PLAYWRIGHT');
})();

const PORT = Number(process.env.PA_PORT || 8310);
if (PORT < 8200 || PORT > 8399) throw new Error('use ports 8200-8399');
const WORK = process.env.PA_WORK || path.join(home, 'work/private-apps');
const SHOTS = process.env.PA_SHOTS || path.join(WORK, 'pa4c-shots');
const FIXTURE = path.join(WORK, 'pa4c-fixture');
const site = (label, p = '/') => `http://${label}.gw.localhost:${PORT}${p}`;
const CTL = `http://localhost:${PORT}/_ctl`;
const ctl = (q) => fetch(`${CTL}/set?${q}`);
const point = (label, variant) => fetch(`${CTL}/point?label=${label}&variant=${variant}`);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const rows = [];
const row = (name, ok, detail = '') => {
  rows.push({ name, ok, detail });
  console.log((ok ? 'PASS' : 'FAIL') + '  ' + name + (detail ? '  - ' + detail : ''));
};

fs.mkdirSync(SHOTS, { recursive: true });
const keys = buildFixture(FIXTURE, {});
const gw = spawn(process.execPath, [path.join(here, 'gateway.mjs'), FIXTURE, String(PORT)], { stdio: ['ignore', 'inherit', 'inherit'] });
const gwPid = gw.pid;
const stop = () => {
  try { process.kill(gwPid); } catch (e) { /* gone */ }
};
process.on('exit', stop);
for (const sig of ['SIGINT', 'SIGTERM']) process.on(sig, () => { stop(); process.exit(1); });
for (let i = 0; i < 50; i++) {
  try { await fetch(`http://localhost:${PORT}/ar-io/info`); break; } catch (e) { await sleep(100); }
}

const exec = process.env.PA_CHROMIUM || path.join(home, '.cache/ms-playwright/chromium-1254/chrome-linux-arm64/chrome');
const browser = await pw.chromium.launch({ headless: true, executablePath: exec });

const SIZES = { phone320: { width: 320, height: 700 }, phone360: { width: 360, height: 740 }, phone390: { width: 390, height: 844 }, desktop: { width: 1280, height: 800 } };
const SCHEMES = ['dark', 'light'];
const state = async (page) => page.evaluate(() => document.documentElement.dataset.paState);
const until = async (page, want, ms = 20000) => {
  const t = Date.now();
  while (Date.now() - t < ms) {
    if ((await state(page).catch(() => '')) === want) return true;
    await sleep(100);
  }
  return false;
};

const external = [];
const allowed = (u) => {
  const x = new URL(u);
  return x.hostname === 'localhost' || x.hostname.endsWith('.localhost') || x.protocol === 'data:' || x.protocol === 'blob:';
};

/** One scenario: open a page per size and scheme, get it into [want], run [shot]. */
async function scenario(file, want, { prep, setup, sizes = ['phone360', 'phone390', 'desktop'] }) {
  for (const scheme of SCHEMES) {
    for (const size of sizes) {
      const ctx = await browser.newContext({ viewport: SIZES[size], colorScheme: scheme, deviceScaleFactor: 1 });
      ctx.on('request', (r) => {
        if (!allowed(r.url())) external.push(r.url());
      });
      if (prep) await prep(ctx);
      const page = await ctx.newPage();
      await setup(page, ctx);
      const ok = await until(page, want);
      if (!ok) row(`${file} reaches ${want} (${scheme} ${size})`, false, String(await state(page).catch(() => '?')));
      await sleep(250);
      await page.screenshot({ path: path.join(SHOTS, `${file}-${scheme}-${size}.png`), fullPage: true });
      if (scheme === 'dark' && size === 'phone360') {
        const tree = await page.accessibility.snapshot({ interestingOnly: true });
        fs.writeFileSync(path.join(SHOTS, `${file}.a11y.json`), JSON.stringify(tree, null, 1));
      }
      await ctx.close();
    }
  }
  row(`${file}: screenshots saved`, true);
}

const noInfoLoss = async (page) => page.evaluate(() => document.documentElement.scrollWidth <= document.documentElement.clientWidth);

const seen = {};
await ctl('swDelay=0&cover=0&title=');
await scenario('1-starting', 'starting', {
  setup: async (page) => {
    await ctl('swDelay=60000');
    await page.goto(site('basic'));
  },
});
await ctl('swDelay=0');

await scenario('2-password', 'password', { setup: (p) => p.goto(site('basic')) });

// No owner title: the heading says the app is private.
await ctl('title=%20');
await scenario('2b-password-untitled', 'password', {
  setup: async (p) => {
    await p.goto(site('basic'));
    await until(p, 'password');
    if (!seen.un) {
      seen.un = true;
      const h = await p.evaluate(() => [document.getElementById('pa-heading').textContent, document.getElementById('pa-title').hidden]);
      row('no owner title: the gate heading says "This app is private", and there is no title line', h[0] === 'This app is private' && h[1] === true, JSON.stringify(h));
    }
  },
});
await ctl('title=');

await scenario('3-password-wrong', 'password', {
  setup: async (page) => {
    await page.goto(site('basic'));
    await until(page, 'password');
    await page.fill('#pa-password', 'not the password');
    await page.click('#pa-submit');
    await page.waitForFunction(() => document.getElementById('pa-message').textContent.length > 0, null, { timeout: 30000 });
  },
});

await scenario('4-new-password', 'new-password', {
  setup: async (page, ctx) => {
    await point('moves', 'basic');
    await page.goto(site('moves'));
    await until(page, 'password');
    await page.fill('#pa-password', keys.basic.password);
    await page.click('#pa-submit');
    await page.waitForFunction(() => window.__done, null, { timeout: 40000 });
    await point('moves', 'basic-v2');
    await page.reload();
    await until(page, 'new-password');
    const t = await page.evaluate(() => [document.getElementById('pa-heading').textContent, document.getElementById('pa-detail').textContent, document.getElementById('pa-title').textContent]);
    if (!seen.np) {
      seen.np = true;
      row('new password: the title stays, the heading says so, the line asks for the new one', t[2] === 'Secret app' && t[0] === 'This app has a new password' && t[1] === 'Ask the person who shared it for the new one.', JSON.stringify(t));
    }
  },
});
await point('moves', 'basic');

await scenario('5-network', 'network', {
  setup: async (p) => {
    await ctl('pubDown=1');
    await p.goto(site('basic'));
    await until(p, 'network');
    await ctl('pubDown=0');
  },
});

await scenario('6-regular-window', 'unsupported', {
  prep: (ctx) => ctx.addInitScript(() => Object.defineProperty(Navigator.prototype, 'serviceWorker', { get: () => undefined })),
  setup: (p) => p.goto(site('basic')),
  sizes: ['phone360', 'phone390', 'desktop'],
});

// Opening: submit the right password and hold the app's own files slow.
await scenario('7-opening', 'opening', {
  // The page reloads the moment it is in this state, so the reload is stopped
  // to hold the screen for the shot (the navigation never commits).
  prep: (ctx) =>
    ctx.addInitScript(() => {
      // The loader writes pa_go right before it reloads.
      const set = Storage.prototype.setItem;
      Storage.prototype.setItem = function (k, v) {
        if (k === 'pa_go') setTimeout(() => window.stop(), 0);
        return set.call(this, k, v);
      };
    }),
  setup: async (page) => {
    await ctl('slow=0');
    await page.goto(site('basic'));
    await until(page, 'password');
    await page.fill('#pa-password', keys.basic.password);
    await page.click('#pa-submit');
  },
});
await ctl('slow=0');

// A link that carries the key: no password field, the remember choice and one button.
await scenario('9-link', 'link', {
  setup: (p) => p.goto(site('basic', '/#k=' + keys.basic.publicationKey)),
});
{
  const ctx = await browser.newContext({ viewport: SIZES.phone360 });
  const page = await ctx.newPage();
  await page.goto(site('basic', '/#k=' + keys.basic.publicationKey));
  await until(page, 'link');
  const r = await page.evaluate(() => ({ pw: document.getElementById('pa-password').getBoundingClientRect().height, label: document.getElementById('pa-password-label').getBoundingClientRect().height, remember: document.getElementById('pa-remember').checked, active: document.activeElement.id, heading: document.getElementById('pa-heading').textContent, hash: location.hash.length }));
  row('link state: detail line "Your link opens it."', (await page.textContent('#pa-detail')) === 'Your link opens it.');
  row('link state: no password field or label, remember off by default, focus on Open, key still in the address until used', r.pw === 0 && r.label === 0 && r.remember === false && r.active === 'pa-submit' && r.hash > 0, JSON.stringify(r));
  await page.press('#pa-submit', 'Enter');
  await page.waitForFunction(() => window.__done, null, { timeout: 40000 }).then(() => row('link state: Open (Enter) opens the app', true), () => row('link state: Open (Enter) opens the app', false));
  await ctx.close();
}

// An app with no password: it opens with its link, and the box takes a link or a key.
await scenario('16-linkonly', 'linkonly', {
  setup: async (p) => {
    await p.goto(site('linkonly'));
    await until(p, 'linkonly');
    if (!seen.lo) {
      seen.lo = true;
      const t = await p.evaluate(() => [document.getElementById('pa-title').textContent, document.getElementById('pa-detail').textContent, document.getElementById('pa-password-label').textContent, document.getElementById('pa-password').type]);
      row('link-only app: never asks for a password; "Link or key" box, plain text', t[0] === 'Secret app' && t[1] === 'This app opens with its link. Ask the person who shared it for the full link.' && t[2] === 'Link or key' && t[3] === 'text', JSON.stringify(t));
    }
  },
});

// The block breaks the rules: its own screen, no "wrong password".
await scenario('17-broken', 'broken', {
  setup: async (p) => {
    await p.goto(site('refuse-ctr-js', '/#k=' + keys['refuse-ctr-js'].publicationKey));
    await until(p, 'link');
    await p.click('#pa-submit');
    await until(p, 'broken');
    if (!seen.br) {
      seen.br = true;
      const t = await p.evaluate(() => [document.getElementById('pa-heading').textContent, document.getElementById('pa-detail').textContent, document.getElementById('pa-form').hidden, document.getElementById('pa-message').textContent]);
      row('damaged app: "This app can’t be opened" / "It may be damaged.", no form, no "didn’t open"', t[0] === "This app can’t be opened" && t[1] === 'It may be damaged.' && t[2] === true && t[3] === '', JSON.stringify(t));
    }
  },
});

// A key is remembered but cannot be opened (the gateway is down): the unlock page offers to forget it.
await scenario('18-forget', 'password', {
  setup: async (p) => {
    await ctl('down=0');
    await p.goto(site('basic'));
    await until(p, 'password');
    await p.fill('#pa-password', keys.basic.password);
    await p.check('#pa-remember');
    await p.click('#pa-submit');
    await p.waitForFunction(() => window.__done, null, { timeout: 40000 });
    await p.evaluate(async () => {
      for (const n of await caches.keys()) await caches.delete(n);
      const f = document.createElement('iframe');
      document.body.appendChild(f);
      await f.contentWindow.ServiceWorkerRegistration.prototype.unregister.call(await navigator.serviceWorker.getRegistration());
    });
    await ctl('down=1');
    await p.reload();
    await until(p, 'password', 30000);
    await p.waitForSelector('#pa-forget', { state: 'visible', timeout: 5000 }).catch(() => {});
    if (!seen.fg) {
      seen.fg = true;
      const v = await p.evaluate(() => { const b = document.getElementById('pa-forget').getBoundingClientRect(); return [b.height, document.getElementById('pa-forget').textContent]; });
      row('forget control: shown, 44 px tall, "Forget on this device"', v[0] >= 44 && v[1] === 'Forget on this device', JSON.stringify(v));
    }
    await ctl('down=0');
  },
});
await ctl('down=0');

// The KDF cannot run: a calm message that never says the password was wrong.
await scenario('10-kdf-failure', 'password', {
  setup: async (page) => {
    await ctl('noKdf=1');
    await page.goto(site('basic'));
    await until(page, 'password');
    await page.fill('#pa-password', keys.basic.password);
    await page.press('#pa-password', 'Enter');
    await page.waitForFunction(() => document.getElementById('pa-message').textContent.length > 0, null, { timeout: 30000 });
    if (!seen.kdf) {
      seen.kdf = true;
      const m = await page.evaluate(() => [document.getElementById('pa-message').textContent, document.getElementById('pa-message').dataset.reason, document.getElementById('pa-password').getAttribute('aria-invalid')]);
      row('KDF failure: calm message, reason kdf-load, never "wrong password", field not marked invalid', m[0] === "Couldn’t check the password here. Try again." && m[1] === 'kdf-load' && !/didn't open/.test(m[0]) && m[2] === null, JSON.stringify(m));
    }
  },
});
await ctl('noKdf=0');

// A shared origin (path-form link): no remember box.
await scenario('11-shared-origin', 'password', {
  setup: async (page) => {
    await page.goto(site('pathform', '/' + 'A'.repeat(43) + '/'));
    await until(page, 'password');
    if (!seen.shared) {
      seen.shared = true;
      const h = await page.evaluate(() => [document.getElementById('pa-remember').closest('label').getBoundingClientRect().height, window.__paShared, document.getElementById('pa-remember-hint').getBoundingClientRect().height]);
      const fl = await page.evaluate(() => document.getElementById('pa-forget-link-row').getBoundingClientRect().height);
      row('shared origin: the remember box, its hint and "Copy forget link" are not there', h[0] === 0 && h[1] === true && h[2] === 0 && fl === 0, JSON.stringify([...h, fl]));
    }
  },
});

// The loader file is missing: a visible failure, not a blank page.
await scenario('12-loader-missing', 'unsupported', {
  setup: async (page) => {
    await ctl('noLoader=1');
    await page.goto(site('basic'));
    await until(page, 'unsupported');
  },
});
await ctl('noLoader=0');
{
  const ctx = await browser.newContext({ viewport: SIZES.phone360 });
  const page = await ctx.newPage();
  await ctl('noLoader=1');
  await page.goto(site('basic'));
  await until(page, 'unsupported');
  const t = await page.evaluate(() => [document.getElementById('pa-heading').textContent, document.getElementById('pa-detail').textContent, document.getElementById('pa-reload').getBoundingClientRect().height, document.documentElement.dataset.paReason]);
  row('loader missing: heading, detail and a Reload button', t[0] === 'This app could not start' && t[1] === 'Reload to try again.' && t[2] >= 44 && t[3] === 'loader-missing', JSON.stringify(t));
  await ctl('noLoader=0');
  await page.click('#pa-reload');
  await until(page, 'password');
  row('loader missing: Reload brings the page back once the loader is served', (await state(page)) === 'password');
  await ctx.close();
}

// No script at all.
for (const scheme of SCHEMES) {
  for (const size of ['phone360', 'desktop']) {
    const ctx = await browser.newContext({ viewport: SIZES[size], colorScheme: scheme, javaScriptEnabled: false });
    const page = await ctx.newPage();
    await page.goto(site('basic'));
    await sleep(500);
    if (!seen.ns) {
      seen.ns = true;
      const t = await page.textContent('#pa-noscript');
      row('no script: the page says it needs JavaScript, with no empty link', t === 'This app needs JavaScript to open.' && (await page.isHidden('#pa-footer')), t);
    }
    await page.screenshot({ path: path.join(SHOTS, `13-noscript-${scheme}-${size}.png`), fullPage: true });
    await ctx.close();
  }
}
row('13-noscript: screenshots saved', true);

// The owner's title and cover, and a hostile title that must stay text.
await ctl('cover=1&title=' + encodeURIComponent('Marta\'s <img src=x onerror=window.__pwn=1> field notes, a very long title that has to wrap on a phone without breaking the card'));
await scenario('8-title-cover', 'password', { setup: (p) => p.goto(site('basic')) });
{
  const ctx = await browser.newContext({ viewport: SIZES.phone360 });
  const page = await ctx.newPage();
  await page.goto(site('basic'));
  await until(page, 'password');
  await sleep(500);
  const r = await page.evaluate(() => ({
    pwn: window.__pwn === 1,
    title: document.getElementById('pa-title').textContent,
    imgs: document.querySelectorAll('.pa-col img, #pa-title img').length,
    overflow: document.documentElement.scrollWidth > document.documentElement.clientWidth,
  }));
  row('footer link goes to ardrive.io in a new tab, noopener noreferrer', await page.evaluate(() => { const a = document.getElementById('pa-footer-link'); return a.href === 'https://ardrive.io/' && a.target === '_blank' && a.rel === 'noopener noreferrer'; }));
  row('title with markup stays text, never runs', !r.pwn && r.imgs === 0 && r.title.startsWith('Marta\'s <img'), JSON.stringify(r.title).slice(0, 60));
  row('long title does not overflow at 360 px', !r.overflow);
  await ctx.close();
}
await ctl('cover=0&title=');

// ---- checks on the password screen ----
{
  const ctx = await browser.newContext({ viewport: SIZES.phone360 });
  ctx.on('request', (r) => {
    if (!allowed(r.url())) external.push(r.url());
  });
  const page = await ctx.newPage();
  await page.goto(site('basic'));
  await until(page, 'password');
  const ac = await page.getAttribute('#pa-password', 'autocomplete');
  row('password field has autocomplete=current-password', ac === 'current-password', ac);
  row('remember is off by default (the visitor opts in)', !(await page.isChecked('#pa-remember')));
  row('the owner title is under the mark, then the gate heading and line, and the field carries its hint as a placeholder', (await page.textContent('#pa-title')) === 'Secret app' && (await page.textContent('#pa-heading')) === 'This app is private' && (await page.textContent('#pa-detail')) === 'Enter the password to open it.' && (await page.textContent('label[for=pa-password]')) === 'Password' && (await page.getAttribute('#pa-password', 'placeholder')) === 'Access key or password');
  row('the error container is an alert', (await page.getAttribute('#pa-message', 'role')) === 'alert');
  // Focus order: the field is focused on arrival, then remember, Open, the footer link.
  const order = [];
  order.push(await page.evaluate(() => document.activeElement.id));
  for (let i = 0; i < 3; i++) {
    await page.keyboard.press('Tab');
    order.push(await page.evaluate(() => document.activeElement.id));
  }
  row('focus order: password, reveal toggle, remember, footer link (Open is disabled while the field is empty)', order.join(',') === 'pa-password,pa-reveal,pa-remember,pa-footer-link', order.join(','));
  // Targets.
  const sizes = await page.evaluate(() => ['pa-password', 'pa-submit', 'pa-footer-link'].map((id) => [id, document.getElementById(id).getBoundingClientRect().height]).concat([['remember-row', document.querySelector('.pa-check').getBoundingClientRect().height]]));
  row('targets are at least 44 px tall', sizes.every(([, h]) => h >= 44), JSON.stringify(sizes));
  // Focus is visible.
  await page.focus('#pa-submit');
  await page.keyboard.press('Shift+Tab');
  await page.keyboard.press('Tab');
  const ring = await page.evaluate(() => getComputedStyle(document.activeElement).outlineStyle + ' ' + getComputedStyle(document.activeElement).outlineWidth);
  row('keyboard focus shows a ring', /solid 2px/.test(ring), ring);
  // Enter submits, wrong first.
  await page.fill('#pa-password', 'wrong');
  await page.press('#pa-password', 'Enter');
  await page.waitForFunction(() => document.getElementById('pa-message').textContent.length > 0, null, { timeout: 30000 });
  row('Enter submits; a wrong password says so', (await page.textContent('#pa-message')) === "That didn’t open this app.");
  row('error is attached to the field and focus returns to it', (await page.getAttribute('#pa-password', 'aria-invalid')) === 'true' && (await page.evaluate(() => document.activeElement.id)) === 'pa-password');
  await page.fill('#pa-password', keys.basic.password);
  await page.press('#pa-password', 'Enter');
  await page.waitForFunction(() => window.__done, null, { timeout: 40000 }).then(() => row('Enter submits; the right password opens the app', true), () => row('Enter submits; the right password opens the app', false));
  await ctx.close();
}
// Reduced motion, and no horizontal scroll at 360 on every state.
{
  const ctx = await browser.newContext({ viewport: SIZES.phone360, reducedMotion: 'reduce' });
  const page = await ctx.newPage();
  await page.goto(site('basic'));
  await until(page, 'password');
  row('no horizontal scroll at 360 px', await noInfoLoss(page));
  await ctx.close();
}
// Copy link puts the page's address on the clipboard and says so.
{
  const ctx = await browser.newContext({ viewport: SIZES.phone360, permissions: ['clipboard-read', 'clipboard-write'] });
  await ctx.addInitScript(() => Object.defineProperty(Navigator.prototype, 'serviceWorker', { get: () => undefined }));
  const page = await ctx.newPage();
  await page.goto(site('basic', '/some/deep/path'));
  await until(page, 'unsupported');
  await page.click('#pa-copy');
  await sleep(200);
  const clip = await page.evaluate(() => navigator.clipboard.readText());
  row('Copy link copies the address, and the button says Copied', clip === site('basic', '/some/deep/path') && (await page.textContent('#pa-copy')) === 'Copied', clip);
  const hasStyle = await page.evaluate(() => getComputedStyle(document.getElementById('pa-title')).fontWeight);
  row('stylesheet loads from a deep path', hasStyle === '700', hasStyle);
  await ctx.close();
}

// ---- the final loader fixes: busy, hint, notices, copy fallbacks and details ----
const PERM = ['clipboard-read', 'clipboard-write'];
// Submitting shows what the page is doing, in the status line, and failing puts it back.
await scenario('19-checking-password', 'password', {
  setup: async (page) => {
    await page.goto(site('basic'));
    await until(page, 'password');
    await ctl('configDelay=6000');
    await page.fill('#pa-password', keys.basic.password);
    await page.click('#pa-submit');
    await page.waitForFunction(() => !document.getElementById('pa-busy').hidden, null, { timeout: 5000 });
    if (!seen.chk) {
      seen.chk = true;
      const b = await page.evaluate(() => ({ text: document.getElementById('pa-busy-label').textContent, role: document.getElementById('pa-busy').getAttribute('role'), disabled: document.getElementById('pa-submit').disabled }));
      row('submit with a password: "Checking the password" in the status line, Open disabled', b.text === 'Checking the password' && b.role === 'status' && b.disabled, JSON.stringify(b));
    }
  },
});
await ctl('configDelay=0');
await scenario('19b-opening-link', 'link', {
  setup: async (page) => {
    await page.goto(site('basic', '/#k=' + keys.basic.publicationKey));
    await until(page, 'link');
    await ctl('configDelay=6000');
    await page.click('#pa-submit');
    await page.waitForFunction(() => !document.getElementById('pa-busy').hidden, null, { timeout: 5000 });
    if (!seen.opl) {
      seen.opl = true;
      row('submit with a link key: "Opening" in the status line', (await page.textContent('#pa-busy-label')) === 'Opening');
    }
  },
});
await ctl('configDelay=0');
{
  const ctx = await browser.newContext({ viewport: SIZES.phone360 });
  const page = await ctx.newPage();
  await page.goto(site('basic'));
  await until(page, 'password');
  await page.fill('#pa-password', 'wrong');
  await page.press('#pa-password', 'Enter');
  await page.waitForFunction(() => document.getElementById('pa-message').textContent.length > 0, null, { timeout: 30000 });
  const r = await page.evaluate(() => ({ busy: document.getElementById('pa-busy').hidden, disabled: document.getElementById('pa-submit').disabled }));
  row('a refused password puts the form back (status line hidden, Open enabled)', r.busy === true && r.disabled === false, JSON.stringify(r));
  // The hint and "Copy forget link" are there while the box is ticked, and gone when it is not.
  const vis = () => page.evaluate(() => [!document.getElementById('pa-remember-hint').hidden, !document.getElementById('pa-forget-link-row').hidden]);
  const off = await vis();
  const boxTop = () => page.evaluate(() => document.getElementById('pa-remember').getBoundingClientRect().top);
  const before = await boxTop();
  await page.check('#pa-remember');
  const on = await vis();
  const after = await boxTop();
  row('ticking remember does not move the checkbox', before === after, `${before} -> ${after}`);
  const hint = await page.textContent('#pa-remember-hint');
  await page.uncheck('#pa-remember');
  const off2 = await vis();
  row('the hint and "Copy forget link" show while remember is ticked and hide when it is not', JSON.stringify([off, on, off2]) === '[[false,false],[true,true],[false,false]]' && hint === 'Anyone using this browser can open it.', JSON.stringify([off, on, off2]) + ' ' + hint);
  await ctx.close();
}
// A forget link that could not be copied is shown to copy by hand, unless remember was unticked meanwhile.
{
  const ctx = await browser.newContext({ viewport: SIZES.phone360 });
  const page = await ctx.newPage();
  await page.addInitScript(() => {
    Object.defineProperty(navigator, 'clipboard', { value: { writeText: () => new Promise((res, rej) => { window.__refuse = rej; }) } });
    document.execCommand = () => false;
  });
  await page.goto(site('basic'));
  await until(page, 'password');
  const shown = () => page.evaluate(async () => { window.__refuse(new Error('no')); await new Promise((r) => setTimeout(r, 50)); return !document.getElementById('pa-copy-fallback').hidden; });
  await page.check('#pa-remember');
  await page.click('#pa-forget-link');
  const kept = await shown();
  await page.uncheck('#pa-remember');
  const gone = await page.evaluate(() => document.getElementById('pa-copy-fallback').hidden);
  await page.check('#pa-remember');
  await page.click('#pa-forget-link');
  await page.uncheck('#pa-remember');
  const late = await shown();
  row('a forget link to copy by hand shows only while remember is ticked', kept && gone && !late, JSON.stringify([kept, gone, late]));
  await ctx.close();
}
// A slow worker is not "can't reach the network": the unlock waits, with the status line up.
{
  const ctx = await browser.newContext({ viewport: SIZES.phone360 });
  const page = await ctx.newPage();
  await page.goto(site('basic'));
  await until(page, 'password');
  await ctl('slow=1.5'); // the sealed block takes about 11 s to arrive: the worker is working, and says nothing until it is done
  await page.fill('#pa-password', keys.basic.password);
  await page.click('#pa-submit');
  await sleep(9500);
  await ctl('slow=0');
  const st = await page.evaluate(() => [document.documentElement.dataset.paState, document.getElementById('pa-message').textContent, document.getElementById('pa-busy').hidden]);
  row('a worker still working after 9 s (past the old 8 s) is waited for, not called a network failure', st[0] !== 'network' && st[1] === '' && st[2] === false, JSON.stringify(st));
  await page.waitForFunction(() => window.__done, null, { timeout: 60000 }).then(() => row('...and the app opens when it is done', true), () => row('...and the app opens when it is done', false));
  await ctx.close();
}
// A link-only app whose name moved: ask for the new link, not a password.
await scenario('21-new-link', 'new-link', {
  setup: async (page) => {
    await point('moves', 'linkonly');
    await page.goto(site('moves', '/#k=' + keys.linkonly.publicationKey));
    await until(page, 'link');
    await page.check('#pa-remember');
    await page.click('#pa-submit');
    await page.waitForFunction(() => window.__done, null, { timeout: 40000 });
    await point('moves', 'basic-v2');
    await page.reload();
    await until(page, 'new-password');
    await point('moves', 'linkonly');
    await page.reload();
    await until(page, 'new-link');
    if (!seen.nl) {
      seen.nl = true;
      const t = await page.evaluate(() => [document.getElementById('pa-heading').textContent, document.getElementById('pa-detail').textContent, document.getElementById('pa-password-label').textContent]);
      row('a changed link-only app says "has changed", asks for the new link (never a new password)', /This app has changed/.test(t.join(' ')) && /new link/.test(t[1]) && !/password/.test(t[0] + t[1]) && t[2] === 'Link or key', JSON.stringify(t));
    }
  },
});
await point('moves', 'basic');
// Copy link where the clipboard is refused: the link itself, to press and hold.
await scenario('22-copy-fallback', 'unsupported', {
  prep: (ctx) =>
    ctx.addInitScript(() => {
      Object.defineProperty(Navigator.prototype, 'serviceWorker', { get: () => undefined });
      Object.defineProperty(Navigator.prototype, 'clipboard', { get: () => undefined });
      document.execCommand = () => false;
    }),
  setup: async (page) => {
    await page.goto(site('basic', '/#k=' + keys.basic.publicationKey));
    await until(page, 'unsupported');
    await page.click('#pa-copy');
    await page.waitForSelector('#pa-copy-url', { state: 'visible', timeout: 3000 });
    if (!seen.cf) {
      seen.cf = true;
      const t = await page.evaluate(() => [document.getElementById('pa-detail').textContent, document.getElementById('pa-copy-url').value, document.getElementById('pa-copy-url').readOnly, document.getElementById('pa-copy-hint').textContent, document.getElementById('pa-copy-url').getBoundingClientRect().height]);
      const fullLink = t[1] === site('basic', '/#k=' + keys.basic.publicationKey); // the whole link, key included (a bare prefix would not open the app)
      row('unsupported: detail says to open it in Safari or Chrome; a refused copy shows the link in a readonly field with "Press and hold to copy."', t[0] === 'Copy the link, then open it in Safari or Chrome.' && fullLink && t[2] && t[3] === 'Press and hold to copy.' && t[4] >= 44, JSON.stringify([t[0], fullLink, t[2], t[3], t[4]]));
    }
  },
  sizes: ['phone360', 'desktop'],
});
// Copy details, on the error screens: the reason, the builds, the worker state and a class and a code per failure. Nothing else.
{
  const ctx = await browser.newContext({ viewport: SIZES.phone360, permissions: PERM });
  const page = await ctx.newPage();
  await ctl('pubDown=1');
  await page.goto(site('basic'));
  await until(page, 'network');
  await ctl('pubDown=0');
  await page.click('#pa-details');
  await sleep(200);
  const clip = await page.evaluate(() => navigator.clipboard.readText());
  row('network screen: "Copy details" copies the reason, the loader build, the worker state and recent failures', /^Private app details\nreason: config\nloader: \d{4}-\d{2}-\d{2}\nworker: [^\n]+\nrecent: [^\n]+$/.test(clip) && !/http|\//.test(clip.replace(/\n/g, ' ').replace(/Private app details/, '')) , JSON.stringify(clip));
  await ctx.close();
}
{
  const ctx = await browser.newContext({ viewport: SIZES.phone360, permissions: PERM });
  await ctx.addInitScript(() => Object.defineProperty(Navigator.prototype, 'serviceWorker', { get: () => undefined }));
  const page = await ctx.newPage();
  await page.goto(site('basic'));
  await until(page, 'unsupported');
  await page.click('#pa-details');
  await sleep(200);
  const clip = await page.evaluate(() => navigator.clipboard.readText());
  row('unsupported screen: "Copy details" says why (the worker could not register) and that there is no worker', /reason: register-TypeError\nloader: \d{4}-\d{2}-\d{2}\nworker: none/.test(clip), JSON.stringify(clip));
  await ctx.close();
}
{
  // The worker's failures are class:reason only.
  const ctx = await browser.newContext({ viewport: SIZES.phone360 });
  const page = await ctx.newPage();
  await page.goto(site('basic'));
  await until(page, 'password');
  // A known failure: the worker is asked to open with publication.json down, which it notes as net:config.
  await ctl('configDown=1');
  await page.evaluate(() => new Promise((res) => { const ch = new MessageChannel(); ch.port1.onmessage = () => res(); navigator.serviceWorker.controller.postMessage({ t: 'unlock', key: 'A'.repeat(43), remember: false, page: false }, [ch.port2]); }));
  await ctl('configDown=0');
  const st = await page.evaluate(() => new Promise((res) => { const ch = new MessageChannel(); ch.port1.onmessage = (e) => res(e.data); navigator.serviceWorker.controller.postMessage({ t: 'status' }, [ch.port2]); }));
  row('the worker status carries a build and failures as "class:reason" only, and reports the failure that was forced (net:config)', typeof st.build === 'string' && /^\d{4}-\d{2}-\d{2}$/.test(st.build) && Array.isArray(st.fails) && st.fails.includes('net:config') && st.fails.length <= 20 && st.fails.every((f) => /^[a-z0-9]+:[a-z-]+$/.test(f)), JSON.stringify(st));
  await ctx.close();
}
// "Remember" that the browser would not keep: the visitor is told, and the tab holds the key for now.
await scenario('23-not-kept', 'opening', {
  prep: (ctx) =>
    ctx.addInitScript(() => {
      const set = Storage.prototype.setItem;
      Storage.prototype.setItem = function (k, v) {
        if (k === 'pa_go') setTimeout(() => window.stop(), 0);
        return set.call(this, k, v);
      };
    }),
  setup: async (page) => {
    // A database of a newer version already there: the worker's store cannot be opened, so nothing can be kept.
    await page.goto(site('basic', '/_pa/unlock.css'));
    await page.evaluate(() => new Promise((res, rej) => { const r = indexedDB.open('private-app', 7); r.onupgradeneeded = () => r.result.createObjectStore('kv'); r.onsuccess = () => { r.result.close(); res(true); }; r.onerror = () => rej(r.error); }));
    await page.goto(site('basic'));
    await until(page, 'password');
    await page.fill('#pa-password', keys.basic.password);
    await page.check('#pa-remember');
    await page.click('#pa-submit');
    await page.waitForFunction(() => document.documentElement.dataset.paState === 'opening', null, { timeout: 30000 });
    if (!seen.nk) {
      seen.nk = true;
      const t = await page.evaluate(() => [document.getElementById('pa-detail').textContent, !!sessionStorage.getItem('__pa_k')]);
      row('remember on but not kept: "This browser didn’t keep it. You’ll need it again next time.", and the tab holds the key', t[0] === "This browser didn’t keep it. You’ll need it again next time." && t[1] === true, JSON.stringify(t));
      // The worker agrees: the key is not remembered (it lives with this tab), whatever the unlock said first.
      const mem = await page.evaluate(() => new Promise((res) => { const ch = new MessageChannel(); ch.port1.onmessage = (e) => res(e.data.remembered); navigator.serviceWorker.controller.postMessage({ t: 'status' }, [ch.port2]); }));
      row('remember on but not kept: the worker status does not say remembered', mem === false, String(mem));
    }
  },
});
// A page the worker cannot load, styled like the unlock page.
{
  const ctx = await browser.newContext({ viewport: SIZES.phone360 });
  const page = await ctx.newPage();
  await page.goto(site('basic'));
  await until(page, 'password');
  await page.fill('#pa-password', keys.basic.password);
  await page.press('#pa-password', 'Enter');
  await page.waitForFunction(() => window.__done, null, { timeout: 40000 });
  await page.evaluate(async () => { for (const n of await caches.keys()) await caches.delete(n); });
  await ctl('down=1');
  await page.goto(site('basic', '/lead-space.html'), { waitUntil: 'domcontentloaded' }).catch(() => {});
  await page.waitForSelector('#pa-reload', { timeout: 30000 }).catch(() => {});
  await sleep(300);
  for (const scheme of SCHEMES) {
    await page.emulateMedia({ colorScheme: scheme });
    await page.screenshot({ path: path.join(SHOTS, `24-load-failed-${scheme}-phone360.png`), fullPage: true });
  }
  await page.setViewportSize(SIZES.desktop);
  for (const scheme of SCHEMES) {
    await page.emulateMedia({ colorScheme: scheme });
    await page.screenshot({ path: path.join(SHOTS, `24-load-failed-${scheme}-desktop.png`), fullPage: true });
  }
  const t = await page.evaluate(() => [document.getElementById('pa-heading').textContent, document.getElementById('pa-detail').textContent, document.getElementById('pa-reload').textContent]);
  row('a page that cannot be loaded: styled, "Couldn’t load this page", "Check your connection and try again.", Try again', t[0] === "Couldn’t load this page" && t[1] === 'Check your connection and try again.' && t[2] === 'Try again', JSON.stringify(t));
  await ctl('down=0');
  await ctx.close();
}

// "Remember on this device" ticked: the hint and "Copy forget link", at 320, 360 and desktop widths, dark and light.
await scenario('25-remember-ticked', 'password', {
  setup: async (page) => {
    await page.goto(site('basic'));
    await until(page, 'password');
    await page.check('#pa-remember');
    await sleep(150);
  },
  sizes: ['phone320', 'phone360', 'phone390', 'desktop'],
});
{
  const ctx = await browser.newContext({ viewport: SIZES.phone320, permissions: PERM });
  const page = await ctx.newPage();
  await page.goto(site('basic'));
  await until(page, 'password');
  await page.check('#pa-remember');
  const fit = await page.evaluate(() => ({ over: document.documentElement.scrollWidth > document.documentElement.clientWidth, btn: document.getElementById('pa-forget-link').getBoundingClientRect().height, right: document.getElementById('pa-forget-link').getBoundingClientRect().right <= document.documentElement.clientWidth }));
  await page.click('#pa-forget-link');
  await sleep(200);
  const clip = await page.evaluate(() => navigator.clipboard.readText());
  const label = await page.textContent('#pa-forget-link');
  const live = await page.getAttribute('#pa-forget-link-row', 'aria-live');
  row('320 px: "Copy forget link" fits (no sideways scroll, at least 44 px tall); it copies the lock address and says Copied (the row is aria-live)', !fit.over && fit.right && fit.btn >= 44 && clip === site('basic', '/_pa/lock') && label === 'Copied' && live === 'polite', JSON.stringify({ ...fit, label, live, ok: clip === site('basic', '/_pa/lock') }));
  await ctx.close();
}
await ctl('title=');

// ---- the design system, as computed in the browser (design-system.md) ----
for (const [scheme, errEdge, errFg, link] of [['dark', 'rgb(192, 21, 30)', 'rgb(223, 86, 93)', 'rgb(166, 166, 166)'], ['light', 'rgb(223, 86, 93)', 'rgb(192, 21, 30)', 'rgb(79, 79, 79)']]) {
  for (const [size, vp] of [['phone390', SIZES.phone390], ['desktop', SIZES.desktop]]) {
    const ctx = await browser.newContext({ viewport: vp, colorScheme: scheme });
    const page = await ctx.newPage();
    await page.goto(site('basic'));
    await until(page, 'password');
    const offCentre = await page.evaluate(() => { const c = document.querySelector('.pa-col').getBoundingClientRect(); return Math.abs((c.top + c.bottom) / 2 - innerHeight / 2); }); // the empty form
    const tag = `${scheme} ${size}`;
    const phone = vp.width < 834;
    const open0 = await page.evaluate(() => ({ disabled: document.getElementById('pa-submit').disabled, required: document.getElementById('pa-password').required, novalidate: document.getElementById('pa-form').noValidate }));
    row(`design (${tag}): Open is disabled while the field is empty, and no browser bubble (no required, novalidate)`, open0.disabled && !open0.required && open0.novalidate, JSON.stringify(open0));
    await page.fill('#pa-password', 'x');
    row(`design (${tag}): typing enables Open`, !(await page.evaluate(() => document.getElementById('pa-submit').disabled)));
    // focus: the edge only, no ring on the field
    await page.focus('#pa-password');
    const foc = await page.evaluate(() => { const c = getComputedStyle(document.getElementById('pa-password')); return [c.outlineStyle, c.outlineWidth, c.borderTopColor]; });
    row(`design (${tag}): a focused field has no outline ring (its edge goes to stroke-high)`, foc[0] === 'none' || foc[1] === '0px', JSON.stringify(foc));
    // error edge
    await page.press('#pa-password', 'Enter');
    await page.waitForFunction(() => document.getElementById('pa-message').textContent.length > 0, null, { timeout: 30000 });
    const err = await page.evaluate(() => { const f = getComputedStyle(document.getElementById('pa-password')); const m = getComputedStyle(document.getElementById('pa-message'), '::before'); return { edge: f.borderTopColor, iconW: m.width, iconH: m.height, iconBg: m.backgroundColor, msgSize: getComputedStyle(document.getElementById('pa-message')).fontSize }; });
    row(`design (${tag}): the invalid edge is stroke-red, also while focused`, err.edge === errEdge, `${err.edge} want ${errEdge}`);
    row(`design (${tag}): the error notice has a 20 px status icon in error-fg`, err.iconW === '20px' && err.iconH === '20px' && err.iconBg === errFg, JSON.stringify(err));
    // type scale
    const t = await page.evaluate(() => { const px = (id) => getComputedStyle(document.getElementById(id)).fontSize; return { title: px('pa-title'), heading: px('pa-heading'), detail: px('pa-detail'), check: getComputedStyle(document.querySelector('.pa-check')).fontSize, btn: px('pa-submit'), footnote: px('pa-footnote'), footer: px('pa-footer-link') }; });
    const want = phone ? { title: '21px', heading: '16px', detail: '13px', check: '13px', btn: '15px', footnote: '13px', footer: '12px' } : { title: '22px', heading: '18px', detail: '14px', check: '14px', btn: '16px', footnote: '14px', footer: '12px' };
    row(`design (${tag}): the type scale (title heading4 ${phone ? 21 : 22}, heading paragraphXL ${phone ? 16 : 18}, text paragraphNormal ${phone ? 13 : 14}, button ${phone ? 15 : 16}, footer link small 12)`, JSON.stringify(t) === JSON.stringify(want), JSON.stringify(t));
    // spacing: no value between the scale's steps in the paddings of the controls
    const pad = await page.evaluate(() => ['pa-footer-link', 'pa-details', 'pa-forget'].map((id) => { const e = document.getElementById(id); return e ? getComputedStyle(e).paddingTop : null; }).filter(Boolean));
    row(`design (${tag}): control paddings are on the 4/8/12/16/24 scale`, pad.every((v) => ['4px', '8px', '12px', '16px', '24px'].includes(v)), JSON.stringify(pad));
    // the checkbox
    const cb = await page.evaluate(() => { const c = getComputedStyle(document.getElementById('pa-remember')); const l = getComputedStyle(document.querySelector('.pa-check')); return { appearance: c.appearance, w: c.width, h: c.height, border: c.borderTopWidth, radius: c.borderTopLeftRadius, gap: l.columnGap, row: document.querySelector('.pa-check').getBoundingClientRect().height }; });
    row(`design (${tag}): the checkbox is the app's: 18 px box, 2 px edge, radius 4, 8 px gap, 44 px row`, cb.appearance === 'none' && cb.w === '18px' && cb.h === '18px' && cb.border === '2px' && cb.radius === '4px' && cb.gap === '8px' && cb.row >= 44, JSON.stringify(cb));
    // the reveal toggle
    const rv0 = await page.evaluate(() => ({ type: document.getElementById('pa-password').type, pressed: document.getElementById('pa-reveal').getAttribute('aria-pressed'), label: document.getElementById('pa-reveal').getAttribute('aria-label'), h: document.getElementById('pa-reveal').getBoundingClientRect().height }));
    await page.click('#pa-reveal');
    const rv1 = await page.evaluate(() => ({ type: document.getElementById('pa-password').type, pressed: document.getElementById('pa-reveal').getAttribute('aria-pressed'), label: document.getElementById('pa-reveal').getAttribute('aria-label') }));
    row(`design (${tag}): the reveal toggle is a button with a label and a pressed state, and shows the password`, rv0.type === 'password' && rv0.pressed === 'false' && rv0.label === 'Show password' && rv0.h >= 44 && rv1.type === 'text' && rv1.pressed === 'true' && rv1.label === 'Show password', JSON.stringify([rv0, rv1]));
    // the footer link leaves the app: the new-window icon
    const ico = await page.evaluate(() => getComputedStyle(document.getElementById('pa-footer-link'), '::after').content);
    row(`design (${tag}): the footer link, which leaves the app, carries the new-window icon`, ico !== 'none' && ico !== 'normal', ico);
    // the layout is the viewer's: a bare column on the page background, no card, band, cover or shadow
    const geo = await page.evaluate(() => {
      const col = document.querySelector('.pa-col').getBoundingClientRect();
      const mark = document.querySelector('.pa-mark').getBoundingClientRect();
      const title = document.getElementById('pa-title');
      const root = getComputedStyle(document.getElementById('pa-root'));
      const t = getComputedStyle(title);
      const g = getComputedStyle(document.getElementById('pa-heading'));
      const d = getComputedStyle(document.getElementById('pa-detail'));
      const f = document.getElementById('pa-form').getBoundingClientRect();
      const field = document.querySelector('.pa-field').getBoundingClientRect();
      const btn = document.getElementById('pa-submit').getBoundingClientRect();
      const rem = document.querySelector('.pa-check').getBoundingClientRect();
      return {
        cards: document.querySelectorAll('.pa-card, .pa-band, #pa-cover').length, shadow: getComputedStyle(document.querySelector('.pa-col')).boxShadow, bg: getComputedStyle(document.querySelector('.pa-col')).backgroundColor,
        padding: root.paddingLeft + ' ' + root.paddingRight, colLeft: col.left, colWidth: col.width, maxWidth: getComputedStyle(document.querySelector('.pa-col')).maxWidth,
        mark: [mark.width, mark.height, Math.round(mark.left + mark.width / 2 - document.documentElement.clientWidth / 2)],
        titleAlign: t.textAlign, titleWeight: t.fontWeight, titleTop: Math.round(title.getBoundingClientRect().top - mark.bottom),
        headingAlign: g.textAlign, headingWeight: g.fontWeight, detailAlign: d.textAlign, detailGap: Math.round(document.getElementById('pa-detail').getBoundingClientRect().top - document.getElementById('pa-heading').getBoundingClientRect().bottom),
        fieldH: field.height, fieldW: Math.round(field.width), colInner: Math.round(col.width), btnH: btn.height, btnW: Math.round(btn.width),
        fieldGap: Math.round(field.top - document.getElementById('pa-detail').getBoundingClientRect().bottom), checkGap: Math.round(rem.top - Math.max(field.bottom, document.getElementById('pa-message').textContent ? document.getElementById('pa-message').getBoundingClientRect().bottom : 0)), btnGap: Math.round(btn.top - rem.bottom),
      };
    });
    row(`design (${tag}): a bare centred column (no card, band, cover or shadow), 24 px at its sides, in the middle of the page${phone ? '' : ', at most 420 wide'}`, geo.cards === 0 && geo.shadow === 'none' && geo.bg === 'rgba(0, 0, 0, 0)' && geo.padding === '24px 24px' && offCentre <= 8 && (phone ? geo.colLeft === 24 : geo.colWidth <= 420 && geo.maxWidth === '420px'), JSON.stringify({ cards: geo.cards, shadow: geo.shadow, padding: geo.padding, offCentre, colLeft: geo.colLeft, colWidth: geo.colWidth }));
    row(`design (${tag}): the 64 px ArDrive mark is centred, the title is heading4 Bold centred 16 px under it, the heading and line are centred`, geo.mark[0] === 64 && geo.mark[1] === 64 && Math.abs(geo.mark[2]) <= 1 && geo.titleAlign === 'center' && geo.titleWeight === '700' && geo.titleTop === 16 && geo.headingAlign === 'center' && geo.headingWeight === '600' && geo.detailAlign === 'center' && geo.detailGap === 6, JSON.stringify(geo));
    row(`design (${tag}): the field is 49 px and full width, 16 px under the line; 12 px to the checkbox; 16 px to the 48 px full-width button`, geo.fieldH === 49 && geo.fieldW === geo.colInner && geo.fieldGap === 16 && geo.checkGap === 12 && geo.btnH === 48 && geo.btnW === geo.colInner, JSON.stringify(geo));
    // the face is Wavehaus, from the release's font files
    const face = await page.evaluate(async () => { await document.fonts.ready; return { family: getComputedStyle(document.getElementById('pa-title')).fontFamily.split(',')[0], loaded: [...document.fonts].filter((f) => f.family.replace(/['"]/g, '') === 'Wavehaus' && f.status === 'loaded').map((f) => f.weight).sort() }; });
    row(`design (${tag}): the face is Wavehaus (Book, SemiBold and Bold loaded from the release's files)`, face.family === 'Wavehaus' && JSON.stringify(face.loaded) === JSON.stringify(['400', '600', '700']), JSON.stringify(face));
    await ctx.close();
  }
}
// The link or key field is monospace (and has no reveal toggle).
{
  const ctx = await browser.newContext({ viewport: SIZES.phone390 });
  const page = await ctx.newPage();
  await page.goto(site('linkonly'));
  await until(page, 'linkonly');
  const m = await page.evaluate(() => ({ family: getComputedStyle(document.getElementById('pa-password')).fontFamily, reveal: getComputedStyle(document.getElementById('pa-reveal')).display, h: document.getElementById('pa-password').getBoundingClientRect().height }));
  row('design: the link or key field is monospace, 49 px like the others, and has no reveal toggle', /mono|Menlo|Consolas/i.test(m.family) && m.reveal === 'none' && m.h === 49, JSON.stringify(m));
  await ctx.close();
}

row('no request left the stand-in gateway (all screens)', external.length === 0, external.slice(0, 3).join(' '));
await browser.close();
const fail = rows.filter((r) => !r.ok).length;
fs.writeFileSync(path.join(SHOTS, 'results.json'), JSON.stringify(rows, null, 1));
console.log(`== unlock screens: ${rows.length - fail} pass, ${fail} fail -> ${SHOTS}`);
process.exit(fail ? 1 : 0);
