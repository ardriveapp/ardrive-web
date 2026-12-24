// The dry run of tool/private_app/publish_mainnet.mjs, held to tool/publication/seal.mjs:
// what it builds is a version 3 app publication a reader opens by key and by password,
// every file is real ArFS-layout ciphertext, and nothing secret is printed or needs a wallet.
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import zlib from 'node:zlib';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import http from 'node:http';
import { INDEPENDENT_GATEWAYS, getTyped, assemble, buildIndexHtml, buildManifest, buildPlan, go, itemsOf, manifestTags, readRelease, releasePathOf, verify, LOADER_FILES } from '../publish_mainnet.mjs';
import { openPage, readPrivatePublication, readSealedBlock, decodeStoredGzip, checkStoredLength } from '../../publication/seal.mjs';

const here = path.dirname(fileURLToPath(import.meta.url));
const script = path.join(here, '../publish_mainnet.mjs');
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'pm-test-'));
const app = path.join(tmp, 'app');
fs.mkdirSync(path.join(app, 'assets'), { recursive: true });
fs.writeFileSync(path.join(app, 'index.html'), '<!doctype html><title>x</title><script src="/assets/a.js"></script>' + 'hello '.repeat(500));
fs.writeFileSync(path.join(app, 'assets/a.js'), 'console.log(1);\n'.repeat(300));
fs.writeFileSync(path.join(app, 'assets/p.png'), crypto.randomBytes(900)); // not compressible
fs.writeFileSync(path.join(app, 'sw.js'), '// the app\'s own worker'); // reserved: left out
const PW = 'a test password, not a credential';
const root = path.join(tmp, 'root');

const decrypt = (entry, stored) => {
  const key = Buffer.from(entry.key, 'base64url');
  const iv = Buffer.from(entry.iv, 'base64url');
  const d = crypto.createDecipheriv('aes-256-gcm', key, iv);
  d.setAuthTag(stored.subarray(-16));
  return Buffer.concat([d.update(stored.subarray(0, -16)), d.final()]);
};

test('the built publication opens by link key and by password, as seal.mjs reads it', () => {
  const plan = buildPlan({ appDir: app, label: 'unit', root, password: PW, spa: true, reuse: false });
  const pubText = fs.readFileSync(path.join(plan.dir, 'preview/sites/unit/publication.json'), 'utf8');
  const config = JSON.parse(pubText);
  const { passwordSlot } = readPrivatePublication(config);
  assert.ok(passwordSlot, 'a password slot');
  assert.deepEqual([config.version, config.privacy, config.scope.type], [3, 'private', 'app']);
  assert.equal(config.scope.folderId, plan.appFolderId);
  assert.deepEqual([passwordSlot.m, passwordSlot.t, passwordSlot.p], [65536, 3, 1]);
  const sealedBytes = fs.readFileSync(path.join(plan.dir, 'preview/data', config.sealed.txId));
  assert.equal(sealedBytes.length % 4096, 16, 'the block is padded to 4096, plus the tag');
  const byLink = openPage({ config, sealedBytes, linkKey: plan.publicationKey });
  const byPassword = openPage({ config, sealedBytes, input: PW });
  assert.equal(byLink.via, 'link');
  assert.equal(byPassword.via, 'password');
  assert.deepEqual(byLink.block, byPassword.block);
  assert.ok(readSealedBlock(byLink.block, config));
  assert.equal(byLink.block.index, 'index.html');
  assert.equal(byLink.block.fallback, 'index.html');
  assert.throws(() => openPage({ config, sealedBytes, input: 'wrong' }));
  // the reserved path is left out, the rest is listed
  assert.deepEqual(Object.keys(byLink.block.paths).sort(), ['assets/a.js', 'assets/p.png', 'index.html']);
  assert.deepEqual(plan.leftOut.map((l) => l.path), ['sw.js']);
  // every entry: a stored file of the right length that decrypts to the plaintext rule
  for (const [p, e] of Object.entries(byLink.block.paths)) {
    const stored = fs.readFileSync(path.join(plan.dir, 'preview/data', e.dataTxId));
    checkStoredLength(e, stored.length);
    assert.equal(Buffer.from(e.iv, 'base64url').length, 12);
    const plain = decrypt(e, stored);
    const out = e.encoding === 'gzip' ? decodeStoredGzip(plain, { size: e.size }) : plain;
    assert.ok(out.equals(fs.readFileSync(path.join(app, p))), p);
  }
  assert.equal(byLink.block.paths['assets/a.js'].encoding, 'gzip');
  assert.equal(byLink.block.paths['assets/p.png'].encoding, undefined);
});

test('a multi-page app has no fallback, and a link-only one has no slot', () => {
  const plan = buildPlan({ appDir: app, label: 'mpa-unit', root, reuse: false });
  const config = JSON.parse(fs.readFileSync(path.join(plan.dir, 'preview/sites/mpa-unit/publication.json'), 'utf8'));
  assert.deepEqual(config.slots, []);
  const sealedBytes = fs.readFileSync(path.join(plan.dir, 'preview/data', config.sealed.txId));
  const { block } = openPage({ config, sealedBytes, linkKey: plan.publicationKey });
  assert.equal('fallback' in block, false);
});

test('real ids go into the sealed block and publication.json, and the page still opens', () => {
  const plan = buildPlan({ appDir: app, label: 'ids', root, password: PW, reuse: false });
  const ids = Object.fromEntries(plan.files.map((f) => [f.path, crypto.randomBytes(32).toString('base64url')]));
  const owner = crypto.randomBytes(32).toString('base64url');
  const a = assemble(plan, { ids, owner, sealedTxId: crypto.randomBytes(32).toString('base64url') });
  const config = JSON.parse(a.publicationJson);
  assert.equal(config.owner, owner);
  const opened = openPage({ config, sealedBytes: a.sealedBytes, input: PW });
  for (const f of plan.files) assert.equal(opened.block.paths[f.path].dataTxId, ids[f.path]);
});

test('the manifest holds the loader and publication files only, with the publication tags', () => {
  const id = () => crypto.randomBytes(32).toString('base64url');
  const loader = Object.fromEntries(Object.keys(LOADER_FILES).map((p) => [p, id()]));
  const m = JSON.parse(buildManifest(loader, { 'index.html': 'I'.repeat(43), 'publication.json': id(), sealed: id() }));
  assert.deepEqual(Object.keys(m.paths), ['_pa/argon2.umd.min.js', '_pa/core.js', '_pa/kdf-worker.js', '_pa/loader.js', '_pa/unlock.css', '_pa/wavehaus-400.otf', '_pa/wavehaus-600.otf', '_pa/wavehaus-700.otf', 'index.html', 'publication.json', 'sealed', 'sw.js']);
  assert.deepEqual(m.index, { path: 'index.html' });
  assert.deepEqual(m.fallback, { id: 'I'.repeat(43) });
  const tags = Object.fromEntries(manifestTags({ driveId: 'd', publicationId: 'p', appFolderId: 'f' }));
  assert.deepEqual(tags, { ArFS: '0.15', 'Entity-Type': 'publication', 'Drive-Id': 'd', 'Publication-Id': 'p', 'Publication-Scope': 'f', 'Publication-Version': '3', 'Publication-Kind': 'app' });
  assert.throws(() => buildManifest(loader, { 'index.html': 'x' }), /no publication.json/);
});

test('index.html is the unlock page with the title, noindex, and one title tag', () => {
  const unlock = fs.readFileSync(path.join(here, '../../../web/private-app/unlock.html'), 'utf8');
  const html = buildIndexHtml(unlock, { title: 'My <app> & "co"' });
  assert.equal((html.match(/<title>/g) || []).length, 1);
  assert.match(html, /<title>My &lt;app&gt; &amp; &quot;co&quot;<\/title>/);
  assert.match(html, /<meta name="robots" content="noindex">/);
  assert.match(html, /<meta name="ardrive-publication" content="publication.json">/);
  assert.ok(html.indexOf('<meta charset') < html.indexOf('<meta name="robots"'));
});

test('the item list is the upload order and sizes the plan', () => {
  const plan = buildPlan({ appDir: app, label: 'items', root, password: PW, spa: true, reuse: false });
  const items = itemsOf(plan);
  assert.deepEqual(items.map((i) => i.kind), ['data', 'data', 'data', 'sealed', 'publication', 'index', 'manifest'], "the loader is the release's own: not uploaded, not quoted");
  assert.ok(items.every((i) => i.bytes > 0));
});

test('the dry run needs no wallet, prints no key or password, and --go needs --max-winc', () => {
  // HOME is empty: a read of ~/.config/ardrive-e2e/env would fail, and the run must not try.
  const home = path.join(tmp, 'home');
  fs.mkdirSync(home);
  const run = (...args) => spawnSync(process.execPath, [script, app, '--name', 'cli', '--no-quote', '--out-root', path.join(tmp, 'cli-root'), ...args], { env: { PATH: process.env.PATH, HOME: home }, encoding: 'utf8' });
  const r = run('--password', PW, '--spa');
  assert.equal(r.status, 0, r.stderr);
  const plan = JSON.parse(fs.readFileSync(path.join(tmp, 'cli-root/cli/plan.json'), 'utf8'));
  for (const secret of [plan.publicationKey, PW, plan.files[0].entry.key]) assert.ok(!r.stdout.includes(secret) && !r.stderr.includes(secret));
  assert.match(r.stdout, /items {4}7, estimated \d+ bytes/);
  assert.equal(fs.statSync(path.join(tmp, 'cli-root/cli/plan.json')).mode & 0o777, 0o600);
  assert.equal(fs.statSync(path.join(tmp, 'cli-root/cli/preview-link.txt')).mode & 0o777, 0o600);
  assert.ok(!fs.existsSync(path.join(home, '.config')));
  assert.ok(!fs.readFileSync(path.join(tmp, 'cli-root/cli/plan.json'), 'utf8').includes(PW), 'the password is never written');
  const g = run('--go');
  assert.notEqual(g.status, 0);
  assert.match(g.stderr, /--max-winc/);
  const noRelease = run('--go', '--max-winc', '5');
  assert.notEqual(noRelease.status, 0);
  assert.match(noRelease.stderr, /--release/);
  assert.ok(!fs.existsSync(path.join(home, '.config')), 'refused before any wallet is read');
});

// A release as the gateway serves it: a manifest and the files it lists.
function fakeRelease({ unlock = true, privateApps = 1, version = '3.0.0', change = null } = {}) {
  const root2 = path.join(here, '../../..');
  const files = {};
  const paths = {};
  let n = 0;
  const nextId = () => String.fromCharCode(65 + (n++ % 26)).repeat(43);
  for (const p of Object.keys(LOADER_FILES)) {
    const rp = releasePathOf(p);
    files[rp] = fs.readFileSync(path.join(root2, LOADER_FILES[p][0]));
    paths[rp] = { id: nextId() };
  }
  if (unlock) { files['private-app/unlock.html'] = fs.readFileSync(path.join(root2, 'web/private-app/unlock.html')); paths['private-app/unlock.html'] = { id: nextId() }; }
  files['publication-capabilities.json'] = Buffer.from(JSON.stringify({ privateApps })); paths['publication-capabilities.json'] = { id: nextId() };
  files['version.json'] = Buffer.from(JSON.stringify(version === null ? {} : { version })); paths['version.json'] = { id: nextId() };
  if (change) files[change] = Buffer.from('// not the branch\n');
  const manifestId = 'M'.repeat(43);
  const byId = Object.fromEntries(Object.entries(paths).map(([rp, { id }]) => [id, files[rp]]));
  const fetchBytes = async (url) => {
    if (url.endsWith(`/raw/${manifestId}`)) return Buffer.from(JSON.stringify({ manifest: 'arweave/paths', paths }));
    const raw = url.split('/raw/')[1];
    if (raw && byId[raw]) return byId[raw]; // a transaction by its id, on any gateway
    const rp = url.split(`/${manifestId}/`)[1];
    if (!files[rp]) throw new Error('404 ' + rp);
    return files[rp];
  };
  return { manifestId, fetchBytes, paths, files };
}

test('--go refuses without a release, and a release is read and checked before it is trusted', async () => {
  const plan = buildPlan({ appDir: app, label: 'rel', root, password: PW, spa: true, reuse: false });
  await assert.rejects(go(plan, { maxWinc: '5' }, { jwk, turbo: fakeTurbo().turbo }), /--release/);
  const good = fakeRelease();
  const rel = await readRelease(good.manifestId, { fetchBytes: good.fetchBytes, independent: ['https://witness.test'] });
  assert.equal(rel.witness, 'https://witness.test');
  assert.deepEqual([rel.version, rel.manifest], ['3.0.0', good.manifestId]);
  assert.equal(rel.loaderIds['sw.js'], good.paths['private-app/sw.js'].id);
  assert.equal(rel.loaderIds['_pa/argon2.umd.min.js'], good.paths['js/hash-wasm/argon2.umd.min.js'].id);
  for (const [what, opts, re] of [
    ['a loader file that differs', { change: 'private-app/core.js' }, /differs from this branch/],
    ['no unlock.html', { unlock: false }, /does not list private-app\/unlock.html/],
    ['no privateApps', { privateApps: 0 }, /does not list privateApps/],
    ['no version', { version: null }, /has no version/],
  ]) {
    const bad = fakeRelease(opts);
    await assert.rejects(readRelease(bad.manifestId, { fetchBytes: bad.fetchBytes, independent: ['https://witness.test'] }), re, what);
  }
  await assert.rejects(readRelease('short', {}), /43 characters/);
  // The release gateway's own reads are bounded too: a read that never finishes is "try again".
  await assert.rejects(readRelease(good.manifestId, { primaryMs: 50, independent: ['https://witness.test'], fetchBytes: () => new Promise(() => {}) }), /try again/);
  // The independent check: never the release gateway itself, a disagreement refuses, no answer is "try again".
  const GW = 'https://release.test';
  const tried = [];
  const viaGateway = (rel, route) => async (url) => {
    tried.push(url);
    return route(url, rel);
  };
  const seen = await readRelease(good.manifestId, { gateway: GW, independent: [GW, 'https://one.test'], fetchBytes: viaGateway(good, (u) => good.fetchBytes(u)) });
  assert.equal(seen.witness, 'https://one.test');
  await assert.rejects(readRelease(good.manifestId, { gateway: GW, independent: [GW], fetchBytes: good.fetchBytes }), /try again/, 'the release gateway is never its own witness');
  await assert.rejects(readRelease(good.manifestId, {
    gateway: GW, independent: ['https://down.test', 'https://also-down.test'],
    fetchBytes: async (u) => { if (/down\.test|also-down\.test/.test(u)) throw new Error('503'); return good.fetchBytes(u); },
  }), /try again/);
  // The witness lists another transaction, or serves other bytes for the same one: refused.
  // (Two witnesses must differ: one dissenter alone can not be told from a bad witness.)
  await assert.rejects(readRelease(good.manifestId, {
    gateway: GW, independent: ['https://liar.test', 'https://liar2.test'],
    fetchBytes: async (u) => {
      if (/^https:\/\/liar2?\.test\/raw\/M+$/.test(u)) return Buffer.from(JSON.stringify({ paths: { ...good.paths, 'private-app/sw.js': { id: 'Z'.repeat(43) } } }));
      return good.fetchBytes(u);
    },
  }), /another transaction or serve other bytes/);
  await assert.rejects(readRelease(good.manifestId, {
    gateway: GW, independent: ['https://tamper.test', 'https://tamper2.test'],
    fetchBytes: async (u) => (/^https:\/\/tamper2?\.test\/raw\//.test(u) && !u.endsWith(good.manifestId) ? Buffer.from('// changed') : good.fetchBytes(u)),
  }), /another transaction or serve other bytes/);
  // The agreement rule (docs/ArweaveFS.md): one agreeing witness wins; two plausible dissenters refuse; one alone, or
  // witnesses that are broken, can not check.
  const witnessOf = (good, behaviour) => async (u) => {
    const host = u.replace(/^https:\/\//, '').split('/')[0];
    if (host === 'release.test') return good.fetchBytes(u);
    return behaviour[host](u);
  };
  const honest = (good) => async (u) => good.fetchBytes(u);
  const dissent = (good) => async (u) => (u.endsWith(good.manifestId) ? good.fetchBytes(u) : Buffer.from('// changed'));
  const envelope = async () => ({ bytes: Buffer.from(JSON.stringify({ 'accept-ranges': 'bytes', body: '<!doctype html>' })), type: 'application/json' });
  const brokenDns = async () => { throw new Error('getaddrinfo ENOTFOUND'); };
  const run = (behaviour) => readRelease(good.manifestId, { gateway: GW, independent: Object.keys(behaviour).map((h) => `https://${h}`), fetchBytes: witnessOf(good, behaviour) });
  assert.equal((await run({ 'a.test': envelope, 'b.test': brokenDns, 'c.test': honest(good) })).witness, 'https://c.test', 'broken witnesses, then an honest one');
  assert.equal((await run({ 'a.test': dissent(good), 'b.test': honest(good) })).witness, 'https://b.test', 'one dissenter, one agreeing');
  await assert.rejects(run({ 'a.test': dissent(good), 'b.test': dissent(good) }), /refusing/, 'two dissenters');
  await assert.rejects(run({ 'a.test': dissent(good), 'b.test': brokenDns }), /try again/, 'one dissenter alone');
  await assert.rejects(run({ 'a.test': envelope, 'b.test': envelope }), /try again/, 'envelopes are not differences');
  await assert.rejects(run({ 'a.test': brokenDns }), /try again/, 'no witness answering');
  // The envelope shape matters when the primary's type is JSON too: the type alone can't tell it from a difference.
  const jsonTyped = (fn) => async (u) => ({ bytes: await fn(u), type: 'application/json' });
  const jsonEnvelope = async () => ({ bytes: Buffer.from(JSON.stringify({ 'accept-ranges': 'bytes', body: '{}' })), type: 'application/json' });
  const runJson = (behaviour) => readRelease(good.manifestId, {
    gateway: GW, independent: Object.keys(behaviour).map((h) => `https://${h}`),
    fetchBytes: async (u) => (u.startsWith(GW) ? jsonTyped((x) => good.fetchBytes(x))(u) : behaviour[u.replace(/^https:\/\//, '').split('/')[0]](u)),
  });
  // The witnesses' manifests are honest; their file reads are wrapped.
  const wrapsFiles = async (u) => (u.endsWith(good.manifestId) ? { bytes: await good.fetchBytes(u), type: 'application/json' } : jsonEnvelope());
  await assert.rejects(runJson({ 'a.test': wrapsFiles, 'b.test': wrapsFiles }), /try again/, 'JSON envelopes beside a JSON primary');
  // A witness of another media type is a bad witness, not a dissenter.
  const html = async (u) => (u.endsWith(good.manifestId) ? good.fetchBytes(u) : { bytes: Buffer.from('<html>other</html>'), type: 'text/html' });
  await assert.rejects(run({ 'a.test': html, 'b.test': html }), /try again/, 'another type');
  // Some gateways hand gzip-stored files over as they are (no Content-Encoding): the tool's reader decodes them.
  const gz = (bytes) => zlib.gzipSync(bytes);
  assert.deepEqual(zlib.gunzipSync(gz(Buffer.from('x'))), Buffer.from('x'));
  // Some gateways hand gzip-stored files over raw (1f8b, no Content-Encoding): getTyped decodes them, so such a witness
  // agrees; a gzip bomb is refused at the cap.
  const server = http.createServer(async (req, res) => {
    if (req.url === '/x') {
      res.writeHead(200);
      return res.end(zlib.gzipSync(Buffer.from('decoded body')));
    }
    const u = `https://gz.test${req.url}`;
    if (req.url === '/bomb') {
      res.writeHead(200, { 'content-type': 'text/plain' });
      return res.end(zlib.gzipSync(Buffer.alloc(9 * 1024 * 1024)));
    }
    const body = u.endsWith(good.manifestId) ? await good.fetchBytes(u) : zlib.gzipSync(await good.fetchBytes(u));
    res.writeHead(200); // no type, as the stand-in primary has none
    res.end(body);
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const base = `http://127.0.0.1:${server.address().port}`;
  try {
    const viaRaw = async (u) => {
      if (u.startsWith('https://gz.test')) return getTyped(base + u.replace('https://gz.test', ''), { tries: 1 });
      return good.fetchBytes(u);
    };
    const gzWitness = await readRelease(good.manifestId, { gateway: GW, independent: ['https://gz.test'], fetchBytes: viaRaw });
    assert.equal(gzWitness.witness, 'https://gz.test', 'a witness serving the files gzipped raw agrees once decoded');
    const decoded = await getTyped(`${base}/x`, { tries: 1 });
    assert.equal(decoded.type, null);
    assert.ok(decoded.bytes.length > 0, 'decoded, not left as 1f8b');
    assert.notEqual(decoded.bytes[0], 0x1f);
    await assert.rejects(getTyped(`${base}/bomb`, { tries: 1 }), /./, 'a gzip over the decoded cap is an error');
  } finally {
    server.close();
  }
  const bodyOnly = async (u) => (u.endsWith(good.manifestId) ? { bytes: await good.fetchBytes(u), type: 'application/json' } : { bytes: Buffer.from(JSON.stringify({ body: '{}' })), type: 'application/json' });
  await assert.rejects(runJson({ 'a.test': bodyOnly, 'b.test': bodyOnly }), /try again/, 'a body-only envelope beside a JSON primary');
  // CodeRabbit round 2: whitespace before an envelope, origins not strings, array paths, plausibility before the hash,
  // and every witness that confirmed.
  const padded = async () => ({ bytes: Buffer.from('\n ' + JSON.stringify({ 'accept-ranges': 'bytes', body: '{}' })), type: 'application/json' });
  const wrapsPadded = async (u) => (u.endsWith(good.manifestId) ? { bytes: await good.fetchBytes(u), type: 'application/json' } : padded());
  await assert.rejects(runJson({ 'a.test': wrapsPadded, 'b.test': wrapsPadded }), /try again/, 'an envelope with leading whitespace');
  await assert.rejects(readRelease(good.manifestId, { gateway: 'https://one.test:443', independent: ['https://one.test'], fetchBytes: good.fetchBytes }), /try again/, 'the release gateway by another spelling is never its own witness');
  const arrayPaths = async (u) => (u.endsWith(good.manifestId) ? Buffer.from(JSON.stringify({ paths: [] })) : good.fetchBytes(u));
  await assert.rejects(run({ 'a.test': arrayPaths, 'b.test': arrayPaths }), /try again/, 'array paths are not a manifest');
  const wrongType = async (u) => (u.endsWith(good.manifestId) ? good.fetchBytes(u) : { bytes: await good.fetchBytes(u), type: 'text/html' });
  await assert.rejects(run({ 'a.test': wrongType }), /try again/, 'the right bytes under another type do not agree');
  const swId = good.paths['private-app/sw.js'].id;
  const onlySw = async (u) => (u.endsWith(good.manifestId) || u.endsWith(swId) ? good.fetchBytes(u) : brokenDns());
  const notSw = async (u) => (u.endsWith(swId) ? brokenDns() : good.fetchBytes(u));
  const both = await run({ 'a.test': onlySw, 'b.test': notSw });
  assert.deepEqual([...both.witnesses].sort(), ['https://a.test', 'https://b.test'], 'every witness that confirmed a file is reported');
  // Reads: ciphertext is never gunzip-sniffed, an asset has its own bound, and a declared length over the cap cancels the body.
  const cipher = Buffer.concat([Buffer.from([0x1f, 0x8b]), crypto.randomBytes(64)]);
  let closed;
  const closedP = new Promise((resolve) => { closed = resolve; });
  const reads = http.createServer((req, res) => {
    if (req.url === '/cipher') { res.writeHead(200); return res.end(cipher); }
    if (req.url === '/big') { res.writeHead(200); return res.end(Buffer.alloc(60 * 1024 * 1024)); }
    res.on('close', closed);
    res.writeHead(200, { 'content-length': String(10 * 1024 * 1024) });
    res.write('x'); // and never finishes
  });
  await new Promise((resolve) => reads.listen(0, '127.0.0.1', resolve));
  const rbase = `http://127.0.0.1:${reads.address().port}`;
  try {
    assert.deepEqual((await getTyped(`${rbase}/cipher`, { tries: 1, decode: false })).bytes, cipher, 'ciphertext starting 1f8b is left as it is');
    await assert.rejects(getTyped(`${rbase}/cipher`, { tries: 1 }), /./, 'but a release read would decode it');
    assert.equal((await getTyped(`${rbase}/big`, { tries: 1, decode: false, maxBytes: 60 * 1024 * 1024 + 64 })).bytes.length, 60 * 1024 * 1024, 'a 60 MiB asset reads with its own bound');
    await assert.rejects(getTyped(`${rbase}/big`, { tries: 1 }), /size cap/, 'and not under the release-file cap');
    await assert.rejects(getTyped(`${rbase}/declared`, { tries: 1, maxBytes: 1024 }), /size cap/);
    await Promise.race([closedP, new Promise((_, reject) => setTimeout(() => reject(new Error('the body was not cancelled')), 3000))]);
  } finally {
    reads.closeAllConnections?.();
    reads.close();
  }
  // Hardening: one vote per origin, no redirects for a witness, one budget for the whole cross-check.
  await assert.rejects(readRelease(good.manifestId, {
    gateway: GW, independent: ['https://dis.test', 'https://DIS.test:443/'],
    fetchBytes: async (u) => (u.startsWith(GW) ? good.fetchBytes(u) : dissent(good)(u)),
  }), /try again/, 'the same origin spelled twice is one dissenter, not two');
  await assert.rejects(readRelease(good.manifestId, {
    gateway: GW, independent: ['https://dis.test', 'https://dis2.test'],
    fetchBytes: async (u) => (u.startsWith(GW) ? good.fetchBytes(u) : dissent(good)(u)),
  }), /refusing/, 'two operators that dissent still refuse');
  await assert.rejects(readRelease(good.manifestId, {
    gateway: GW, independent: ['https://dis.test', 'http://DIS.test:8080/'],
    fetchBytes: async (u) => (u.startsWith(GW) ? good.fetchBytes(u) : dissent(good)(u)),
  }), /try again/, 'another scheme, port and case of the same host is one operator');
  // The witnesses are ArDrive's own two gateways, whichever is not the release gateway.
  assert.deepEqual(INDEPENDENT_GATEWAYS, ['https://turbo-gateway.com', 'https://ardrive.net']);
  const askedHosts = [];
  const recording = async (u) => { askedHosts.push(new URL(u).hostname); return good.fetchBytes(u.replace(/^https:\/\/[^/]+/, 'https://release.test')); };
  const recordingDissent = async (u) => { const h = new URL(u).hostname; askedHosts.push(h); return h === 'other.example' ? good.fetchBytes(u.replace(/^https:\/\/[^/]+/, 'https://release.test')) : (u.endsWith(good.manifestId) ? good.fetchBytes(u.replace(/^https:\/\/[^/]+/, 'https://release.test')) : Buffer.from('// changed')); };
  await readRelease(good.manifestId, { gateway: 'https://turbo-gateway.com', fetchBytes: recording }).catch(() => {});
  assert.ok(askedHosts.includes('ardrive.net') && askedHosts.every((h) => h === 'turbo-gateway.com' || h === 'ardrive.net'), 'the witness of turbo-gateway.com is ardrive.net');
  askedHosts.length = 0;
  await readRelease(good.manifestId, { gateway: 'https://ardrive.net', fetchBytes: recording }).catch(() => {});
  assert.ok(askedHosts.includes('turbo-gateway.com'), 'and of ardrive.net it is turbo-gateway.com');
  // A release gateway that is neither ArDrive host gets one ArDrive witness, not two: they are one operator.
  askedHosts.length = 0;
  await readRelease(good.manifestId, { gateway: 'https://other.example', fetchBytes: recordingDissent }).catch(() => {});
  assert.deepEqual([...new Set(askedHosts.filter((h) => h !== 'other.example'))], ['turbo-gateway.com'], 'one ArDrive witness for a third release gateway');
  // The release gateway is excluded by host: http://one.test is one.test.
  await assert.rejects(readRelease(good.manifestId, { gateway: 'http://one.test', independent: ['https://one.test'], fetchBytes: good.fetchBytes }), /try again/, 'the release gateway by another scheme is never its own witness');
  // A rejected answer's body is cancelled, not left open.
  let rejectedClosed;
  const rejectedP = new Promise((resolve) => { rejectedClosed = resolve; });
  const rejects503 = http.createServer((req, res) => {
    res.on('close', rejectedClosed);
    res.writeHead(503);
    res.write('x'); // and never finishes
  });
  await new Promise((resolve) => rejects503.listen(0, '127.0.0.1', resolve));
  try {
    await assert.rejects(getTyped(`http://127.0.0.1:${rejects503.address().port}/`, { tries: 1 }), /HTTP 503/);
    await Promise.race([rejectedP, new Promise((_, reject) => setTimeout(() => reject(new Error('the rejected body was left open')), 3000))]);
  } finally {
    rejects503.closeAllConnections?.();
    rejects503.close();
  }
  const hopServer = http.createServer((req, res) => {
    res.writeHead(302, { location: `${hopTarget}${req.url}` });
    res.end();
  });
  let hopTarget = '';
  await new Promise((resolve) => hopServer.listen(0, '127.0.0.1', resolve));
  const hopBase = `http://127.0.0.1:${hopServer.address().port}`;
  const okServer = http.createServer(async (req, res) => {
    res.writeHead(200);
    res.end(await good.fetchBytes(`https://release.test${req.url}`));
  });
  await new Promise((resolve) => okServer.listen(0, '127.0.0.1', resolve));
  hopTarget = `http://127.0.0.1:${okServer.address().port}`;
  try {
    await assert.rejects(getTyped(`${hopBase}/raw/x`, { tries: 1, redirect: 'manual' }), /HTTP 302/, 'a redirect is a failed read');
    // The options are the cross-check's own: whether it asks for redirects not to be followed is what is under test.
    const viaHop = async (u, o) => (u.startsWith('https://hop.test') ? getTyped(hopBase + u.replace('https://hop.test', ''), { ...o, tries: 1 }) : good.fetchBytes(u));
    await assert.rejects(readRelease(good.manifestId, { gateway: GW, independent: ['https://hop.test'], fetchBytes: (u, o) => viaHop(u, o) }), /try again/, 'a witness that redirects does not vouch, whoever it points at');
  } finally {
    hopServer.close();
    okServer.close();
  }
  const clock = Date.now();
  await assert.rejects(readRelease(good.manifestId, {
    gateway: GW, independent: ['a', 'b', 'c', 'd', 'e', 'f'].map((h) => `https://${h}.test`), witnessMs: 300, budgetMs: 500,
    fetchBytes: async (u) => (u.startsWith(GW) ? good.fetchBytes(u) : new Promise(() => {})),
  }), /no witness gateway could confirm/);
  assert.ok(Date.now() - clock < 1500, 'six stalled witnesses at 300 ms are bounded by the 500 ms budget');
  // A witness that answers and then never finishes its body is given up on at the deadline, and the next one is asked.
  const slow = await readRelease(good.manifestId, {
    gateway: GW, independent: ['https://hang.test', 'https://up2.test'], witnessMs: 50,
    fetchBytes: (u) => (u.startsWith('https://hang.test') ? new Promise(() => {}) : good.fetchBytes(u)),
  });
  assert.equal(slow.witness, 'https://up2.test');
  // The first witness is down: the next one is asked.
  const next = await readRelease(good.manifestId, {
    gateway: GW, independent: ['https://down.test', 'https://up.test'],
    fetchBytes: async (u) => { if (u.startsWith('https://down.test')) throw new Error('503'); return good.fetchBytes(u); },
  });
  assert.equal(next.witness, 'https://up.test');
  // The publication.json names the release (version and manifest) in the upload, never the placeholder.
  const viewer = JSON.parse(assemble(plan, { release: rel }).publicationJson).viewer;
  assert.deepEqual([viewer.release, viewer.manifest], ['3.0.0', good.manifestId]);
  assert.equal(JSON.parse(assemble(plan).publicationJson).viewer.release, 'branch', 'the preview keeps its placeholder');
});

// A stand-in for Turbo and the gateway: go() and verify() run end to end with no wallet and no network.
function fakeTurbo({ failFrom = Infinity } = {}) {
  let failures = 0;
  const store = new Map();
  const calls = [];
  const turbo = {
    getBalance: async () => ({ winc: '1000000000000' }),
    getUploadCosts: async ({ bytes }) => bytes.map(() => ({ winc: '1000' })),
    uploadFile: async ({ fileStreamFactory, dataItemOpts }) => {
      if (calls.length === failFrom && failures++ < 3) throw new Error('boom');
      const id = crypto.randomBytes(32).toString('base64url');
      store.set(id, fileStreamFactory());
      calls.push({ id, tags: Object.fromEntries(dataItemOpts.tags.map((t) => [t.name, t.value])) });
      return { id };
    },
  };
  return { turbo, store, calls };
}
const jwk = crypto.generateKeyPairSync('rsa', { modulusLength: 2048 }).privateKey.export({ format: 'jwk' });
const serve = (store) => new Promise((resolve) => {
  const srv = http.createServer((req, res) => {
    const b = store.get((req.url.split('/raw/')[1] || '').split('?')[0]);
    if (!b) { res.writeHead(404); return res.end(); }
    res.writeHead(200, { 'Content-Length': b.length });
    res.end(req.method === 'HEAD' ? undefined : b);
  }).listen(0, '127.0.0.1', () => resolve(srv));
});

test('go uploads in order with the right tags, resumes, stops over the limit, and verify passes', async () => {
  const plan = buildPlan({ appDir: app, label: 'go', root, password: PW, spa: true, reuse: false });
  // A release whose loader transactions the gateway serves: the branch's own bytes under the release's ids.
  const loaderIds = {};
  const releaseStore = new Map();
  for (const [p, [file]] of Object.entries(LOADER_FILES)) {
    const id = crypto.randomBytes(32).toString('base64url');
    loaderIds[p] = id;
    releaseStore.set(id, fs.readFileSync(path.join(here, '../../..', file)));
  }
  const release = { version: '3.0.0', manifest: crypto.randomBytes(32).toString('base64url'), loaderIds };
  const quiet = console.log;
  console.log = () => {};
  try {
    const over = fakeTurbo();
    await assert.rejects(go(plan, { maxWinc: '5', release }, { jwk, turbo: over.turbo }), /over --max-winc/);
    assert.equal(over.calls.length, 0);

    const f = fakeTurbo({ failFrom: 5 }); // the sixth upload fails all three attempts of the first run
    await assert.rejects(go(plan, { maxWinc: '1000000', release }, { jwk, turbo: f.turbo }), /resume/);
    assert.equal(f.calls.length, 5);
    await go(plan, { maxWinc: '1000000', release }, { jwk, turbo: f.turbo });
    const items = itemsOf(plan, release);
    assert.equal(f.calls.length, items.length, 'each item is uploaded once, the resumed run included');
    // order: ciphertext, sealed, publication.json, index, manifest (the loader is the release's)
    const kinds = f.calls.map((c) => (c.tags.Cipher ? 'data' : c.tags['Content-Type'] === 'application/x.arweave-manifest+json' ? 'manifest' : c.tags['Content-Type']));
    assert.deepEqual(kinds.slice(0, 3), ['data', 'data', 'data']);
    assert.equal(kinds.at(-1), 'manifest');
    assert.equal(f.calls[3].tags['Content-Type'], 'application/octet-stream');
    assert.equal(f.calls[4].tags['Content-Type'], 'application/json');
    const m = f.calls.at(-1).tags;
    assert.deepEqual([m['Entity-Type'], m['Publication-Version'], m['Publication-Kind'], m['Publication-Scope'], m['Drive-Id']], ['publication', '3', 'app', plan.appFolderId, plan.driveId]);
    assert.ok(f.calls.every((c) => c.tags['App-Name'] && c.tags['Unix-Time']));
    assert.ok(f.calls.slice(0, 3).every((c) => c.tags['Cipher'] === 'AES256-GCM' && c.tags['Cipher-IV']));

    const published = JSON.parse(fs.readFileSync(path.join(plan.dir, 'published.json'), 'utf8'));
    assert.equal(fs.statSync(path.join(plan.dir, 'published.json')).mode & 0o777, 0o600);
    assert.match(published.link, new RegExp(`/${published.manifestId}/#k=${plan.publicationKey}$`));
    for (const [id, b] of releaseStore) f.store.set(id, b);
    const srv = await serve(f.store);
    const lines = [];
    try {
      const r = await verify(published.manifestId, { root, gateway: `http://127.0.0.1:${srv.address().port}`, deep: true, log: (l) => lines.push(l) });
      assert.deepEqual(r.problems, []);
      assert.ok(r.ok);
      assert.ok(!lines.join('\n').includes(plan.publicationKey));
      // a corrupted data item is a problem
      const config = JSON.parse(f.store.get(published.publicationJsonId).toString('utf8'));
      const { block } = openPage({ config, sealedBytes: f.store.get(published.sealedId), linkKey: plan.publicationKey });
      const bad = f.store.get(block.paths['assets/a.js'].dataTxId);
      bad[bad.length >> 1] ^= 1;
      const r2 = await verify(published.manifestId, { root, gateway: `http://127.0.0.1:${srv.address().port}`, deep: true, log: () => {} });
      assert.equal(r2.ok, false);
      assert.equal(r2.problems.length, 1);
    } finally { srv.close(); }
  } finally { console.log = quiet; }
});

test.after(() => fs.rmSync(tmp, { recursive: true, force: true }));
