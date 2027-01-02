// Facts about the loader files that are frozen into every published app: they must be right before the release.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import test from 'node:test';
import { repo } from './_load.mjs';

const read = (f) => fs.readFileSync(path.join(repo, 'web/private-app', f), 'utf8');
const [sw, loader, html, css] = ['sw.js', 'loader.js', 'unlock.html', 'unlock.css'].map(read);

test('the loader build is a date and the page and the worker carry the same one', () => {
  const a = /const LOADER_BUILD = '(\d{4}-\d{2}-\d{2})'/.exec(sw);
  const b = /const LOADER_BUILD = '(\d{4}-\d{2}-\d{2})'/.exec(loader);
  assert.ok(a && b);
  assert.equal(a[1], b[1]);
});

test('no em dash in anything the loader shows or says', () => {
  for (const [name, src] of [['sw.js', sw], ['loader.js', loader], ['unlock.html', html], ['unlock.css', css]]) assert.ok(!src.includes('—'), name);
});

test('/_pa/lock needs a referrer from the same origin', () => {
  assert.match(sw, /new URL\(req\.referrer\)\.origin === self\.location\.origin/);
});

test('the worker keeps only a status class and a code for its failures, at most 20', () => {
  assert.match(sw, /failures\.length > 20/);
  assert.ok(!/noteFailure\([^)]*(url|id\b|key\b|path)/i.test(sw.replace(/\/\/.*$/gm, '')));
});

test('a streamed read asks the gateway for at most one piece, never "to the end"', () => {
  assert.match(sw, /const CHUNK_BYTES = 2 << 20/);
  assert.match(sw, /upstream\(ent\.dataTxId, from, to, budget\)/);
});

test('the worker build keeps the whole date (YYYY-MM-DD), in the page and in the worker', () => {
  assert.match(loader, /st\.build\.slice\(0, 10\)/);
  assert.match(sw, /const LOADER_BUILD = '\d{4}-\d{2}-\d{2}'/);
});

test('a gateway answer that is not used has its body cancelled', () => {
  assert.match(sw, /!res\.ok && res\.body\) res\.body\.cancel\(\)/);
  assert.match(sw, /r\.body\.cancel\(\)\.catch\(\(\) => \{\}\); \/\/ refused/);
});

test('the slot loop shares one deadline, and a network failure on the raw key wins over an earlier derivation error', () => {
  assert.match(loader, /const deadline = performance\.now\(\) \+ KDF_MS/);
  assert.match(loader, /deriveInWorker\(p, deadline\)/);
  assert.match(loader, /Math\.min\(KDF_MS, deadline - performance\.now\(\)\)/);
  assert.match(loader, /if \(r === 'network'\) return \{ result: 'network' \};\n\s*\} catch \(e\) \{\n\s*\/\* not the canonical/);
});

test('a read picks its gateway once it is admitted, not before it waits', () => {
  const upstream = sw.slice(sw.indexOf('async function upstream'), sw.indexOf('/** The stored bytes of a data transaction'));
  const read = upstream.indexOf('await beforeRead()');
  const picked = upstream.indexOf('await gateway()');
  assert.ok(read >= 0 && picked >= 0, 'both operations are there');
  assert.ok(read < picked);
});

test('a good configuration read at unlock clears the first missing-publication mark', () => {
  assert.match(sw, /fetched = await fetchConfig\(8000\);\n\s*goneFirst = 0;/);
});

test('a streamed range that delivers every byte owed resets the stall count, before it closes', () => {
  assert.match(sw, /if \(left <= 0 \|\| \(done && pos > end\)\) \{[\s\S]{0,400}delivered\(cur\)/);
  assert.ok(!/reader\.read\(\);?[^\n]*\n[^\n]*softFails/.test(sw), 'readStall itself clears nothing');
});

test('a whole-file read writes the cache only for the publication it began under', () => {
  assert.match(sw, /const cname = snapCache \|\| cacheName;/);
  assert.match(sw, /getPlain\(ent, snap\.cacheName\)/);
  assert.match(sw, /gcm && gen === generation\) await cachePut\(ent\.dataTxId, stored, cname\)/);
});

test('the key is stored before the unlock is visible, and the session flag follows the storage result', () => {
  const at = sw.indexOf('async function unlockNow');
  const body = sw.slice(at, sw.indexOf('/** `unlock` message', at));
  const write = body.indexOf("remembered = await kvSetSafe('key'");
  const commit = body.indexOf('setState(key, !remembered');
  assert.ok(write >= 0 && commit >= 0 && write < commit);
});

test('a streamed piece is checked against its whole Content-Range and cut at the piece', () => {
  assert.match(sw, /Number\(cr\[2\]\) > to/);
  assert.match(sw, /value = value\.subarray\(0, Math\.max\(0, room\)\)/);
});

test('the path probe retries a transient answer and picks the root only for a clear "nothing there"', () => {
  assert.match(html, /r\.status === 404 \|\| r\.status === 410\) return start\('\/'\)/);
  assert.match(html, /if \(\+\+tries >= 3\) return fail\(\)/);
});

test('an unsupported screen keeps the status of a worker that replied', () => {
  assert.match(loader, /if \(workerInfo\.state === 'not started'\) workerInfo\.state = 'none'/);
});

test('the status answer does not wait for the remembered key to open past RESTORE_WAIT_MS', () => {
  assert.match(sw, /const RESTORE_WAIT_MS = 5000/);
  assert.match(sw, /const opening = restore\(\)\.catch\(\(\) => \{\}\);\s+await Promise\.race\(\[opening, sleep\(RESTORE_WAIT_MS\)\]\)/);
});

test('waits that only matter while the worker runs use the monotonic clock (a wall-clock step back must not hold them)', () => {
  assert.match(sw, /const tick = \(\) => performance\.now\(\)/);
  const nav = sw.slice(sw.indexOf('async function checkNameMove'), sw.indexOf('async function handle('));
  assert.ok(!nav.includes('Date.now()'), 'the name-move check');
  const restoreAt = sw.indexOf('function restore()');
  assert.ok(!sw.slice(restoreAt, restoreAt + 1800).includes('Date.now()'), 'restore');
  const pause = sw.slice(sw.indexOf('async function beforeRead'), sw.indexOf('/** At most MAX_FETCHES'));
  assert.ok(!pause.includes('Date.now()'), 'the shared pause');
});

test('the stored probe cooldown is read once per worker and held on the monotonic clock, at most PROBE_FAIL_TTL_MS', () => {
  assert.match(sw, /if \(!probeFailRead\) \{/);
  assert.match(sw, /Math\.min\(PROBE_FAIL_TTL_MS, stored - now\)/);
  assert.match(sw, /if \(probeFailedUntil > tick\(\)\) return unconfirmed\(\);/);
  assert.ok(!/storedFail > now/.test(sw), 'the wall-clock deadline is not compared on every discovery');
});

test('Wavehaus: three faces from the loader paths, swapped in, with the system stack as the fallback', () => {
  for (const w of ['400', '600', '700']) assert.match(css, new RegExp(`font-weight: ${w};[^}]*font-display: swap;[^}]*src: url\\('wavehaus-${w}\\.otf'\\)`));
  assert.match(css, /font-family: Wavehaus, system-ui, -apple-system/);
  for (const f of ['Wavehaus-66Book', 'Wavehaus-95SemiBold', 'Wavehaus-128Bold']) {
    const size = fs.statSync(path.join(repo, `packages/ardrive_ui/assets/fonts/${f}.otf`)).size;
    assert.ok(size > 10000 && size < 64 * 1024, `${f} is ${size} bytes`);
  }
});

test('the worker\'s own pages use the unlock layout (mark, heading, line), not the old card', () => {
  assert.match(sw, /class="pa-col"><div class="pa-mark"/);
  assert.ok(!/pa-card|pa-band/.test(sw + html + css));
});
