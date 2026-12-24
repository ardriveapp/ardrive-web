// Builds sealed private apps for the browser harness, with the real ArFS
// layout: a 12-byte Cipher-IV, GCM data followed by its tag (counter blocks
// iv || be32(2 + n)), CTR counter blocks iv || be32(n), and the publication
// made by tool/publication/seal.mjs (version 3, scope app, Argon2id slot).
// Nothing here is the spike's old 16-byte-IV format.
//
//   node tool/private_app/build_fixture.mjs <outDir> [--clip <file.webm>]
//
// outDir gets:
//   data/<txid>                 the stored bytes of every file and sealed block
//   sites/<variant>/publication.json
//   keys.json                   per variant: the publication key and the password
//   manifest.json               what the harness needs to know about the files
//
// The keys, passwords and IVs are test values made fresh each run; nothing
// here is a credential.

import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import zlib from 'node:zlib';
import { fileURLToPath } from 'node:url';
import {
  b64u,
  buildPrivatePublicationJson,
  padSealedBlock,
  passwordSlot,
  sealBlock,
  ARGON2_DEFAULTS,
} from '../publication/seal.mjs';

const here = path.dirname(fileURLToPath(import.meta.url));
const repo = path.resolve(here, '../..');
const APP_SRC = path.join(here, 'fixture_app');
const UPLOADER = path.join(repo, 'test/publication/fixtures/uploader/uploader-bytes.json');

const FAST = { m: 8192, t: 1, p: 1 };
const rand = (n) => crypto.randomBytes(n);
const txid = () => b64u(rand(32));
const uuid = () => crypto.randomUUID();

// ---- the ArFS layout, as Dart's ardrive_crypto writes it ----
const counterBlock = (iv, n) => {
  const b = Buffer.alloc(16);
  Buffer.from(iv).copy(b);
  b.writeUInt32BE(n, 12);
  return b;
};
/** Stored bytes of a file: GCM = data || tag under a 12-byte IV; CTR = data, counter iv || be32(0). */
export function encryptFile(cipher, key, iv, plaintext) {
  if (cipher === 'AES256-GCM') {
    const c = crypto.createCipheriv('aes-256-gcm', key, iv);
    return Buffer.concat([c.update(plaintext), c.final(), c.getAuthTag()]);
  }
  const c = crypto.createCipheriv('aes-256-ctr', key, counterBlock(iv, 0));
  return Buffer.concat([c.update(plaintext), c.final()]);
}

// ---- generated content (deterministic) ----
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
  const row = Buffer.concat([Buffer.from([0]), Buffer.alloc(w * 3).map((_, i) => rgb[i % 3])]);
  return Buffer.concat([Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]), chunk('IHDR', ihdr), chunk('IDAT', zlib.deflateSync(Buffer.concat(Array(h).fill(row)))), chunk('IEND', Buffer.alloc(0))]);
};
const wav = (seconds) => {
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
};
export const ramp = (n) => Buffer.from(Uint8Array.from({ length: n }, (_, i) => (i * 7 + (i >> 8)) & 255));
/** A compressible SVG of about [bytes]: a large compressed image, the case a streamer would get wrong. */
const bigSvg = (bytes) => {
  const head = '<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64">';
  const rect = '<rect x="1" y="1" width="2" height="2" fill="#0c2238"/>\n';
  return Buffer.from(head + rect.repeat(Math.ceil(bytes / rect.length)) + '</svg>');
};

const TYPES = {
  '.html': 'text/html; charset=utf-8', '.js': 'text/javascript', '.css': 'text/css', '.json': 'application/json',
  '.png': 'image/png', '.wav': 'audio/wav', '.webm': 'video/webm', '.txt': 'text/plain; charset=utf-8', '.svg': 'image/svg+xml',
};
const walk = (d, p = '') => fs.readdirSync(path.join(d, p), { withFileTypes: true }).flatMap((e) => (e.isDirectory() ? walk(d, p + e.name + '/') : [p + e.name]));

/**
 * The app's files: [{ path, plain, type, cipher, encoding?, stored? }].
 * `stored` is what is encrypted when it is not `plain` (gzip, or hostile bytes).
 */
function appFiles({ marker, config, clip, extra = [] }) {
  const files = [];
  const add = (p, plain, extra = {}) => files.push({ path: p, plain, type: extra.type || TYPES[path.extname(p)] || 'application/octet-stream', cipher: 'AES256-GCM', ...extra });
  for (const rel of walk(APP_SRC)) {
    let body = fs.readFileSync(path.join(APP_SRC, rel));
    if (rel === 'index.html' && !clip) body = Buffer.from(body.toString().replace(/<video[^>]*><\/video>\n?/, ''));
    add(rel, body);
  }
  add('config.json', Buffer.from(JSON.stringify({ marker, ...config })));
  add('assets/logo.png', png(48, 48, [200, 30, 60]));
  add('assets/bg.png', png(8, 8, [240, 240, 250]));
  add('media/long.wav', wav(60), { cipher: 'AES256-CTR' }); // stands in for a file over 100 MiB
  add('media/big.wav', wav(34));
  if (clip) add('media/clip.webm', fs.readFileSync(clip));
  // gzip: stored compressed, `size` is the decoded length
  const notes = Buffer.from('compressed notes\n'.repeat(400));
  add('notes.txt', notes, { encoding: 'gzip', stored: zlib.gzipSync(notes) });
  const svg = bigSvg(3 * 1024 * 1024);
  add('big.svg', svg, { encoding: 'gzip', stored: zlib.gzipSync(svg) });
  add('data/large.bin', ramp(12 * 1024 * 1024), { type: 'application/octet-stream' }); // GCM, not media, over the 8 MiB the worker keeps: read whole once, then cut by range from memory
  // reserved paths the loader shadows
  add('sw.js', Buffer.from('// the app\'s own worker: the loader must not serve this\n'));
  add('publication.json', Buffer.from('{"app":"not the publication"}'));
  add('_pa/loader.js', Buffer.from('// not the loader\n'));
  // unicode, and a directory with its own index
  add('ünï/café.txt', Buffer.from('café\n'));
  // hostile data a reader must not serve
  add('bad-gzip.txt', Buffer.from('this says gzip and is not'), { encoding: 'gzip' });
  // A page whose type has a leading space: the worker and the headers must read it as HTML alike.
  add('lead-space.html', Buffer.from('<!doctype html><html><head><title>lead</title></head><body>lead space</body></html>'), { type: ' text/html' });
  add('tampered.js', Buffer.from('window.__tampered = true;'), { tamper: true });
  for (const e of extra) add(e.path, e.plain, e);
  return files;
}

/** The real uploader's bytes as paths of the app: the harness compares what the loader serves with the plaintext rule. */
function uploaderFiles() {
  if (!fs.existsSync(UPLOADER)) return [];
  const j = JSON.parse(fs.readFileSync(UPLOADER, 'utf8'));
  const key = Buffer.from(j.key, 'base64url');
  const out = [];
  for (const c of j.cases) {
    const stored = c.stored ? Buffer.from(c.stored, 'base64url') : null;
    const plain = stored ? zlib.gunzipSync(stored) : c.plaintextRule === 'ramp' ? ramp(c.size) : null;
    if (!plain) continue;
    out.push({
      path: 'uploader/' + c.name.replace(/[^a-z0-9]+/gi, '-').toLowerCase() + '.bin',
      plain, type: 'application/octet-stream', cipher: c.cipher, encoding: c.encoding, iv: Buffer.from(c.iv, 'base64url'),
      key, ciphertext: Buffer.from(c.ciphertext, 'base64url'),
    });
  }
  return out;
}

function selfCheck() {
  // Our encryption must reproduce the real uploader's ciphertext, byte for byte.
  if (!fs.existsSync(UPLOADER)) return;
  const j = JSON.parse(fs.readFileSync(UPLOADER, 'utf8'));
  const key = Buffer.from(j.key, 'base64url');
  let n = 0;
  for (const c of j.cases) {
    if (c.plaintextRule !== 'ramp') continue;
    const mine = encryptFile(c.cipher, key, Buffer.from(c.iv, 'base64url'), ramp(c.size));
    if (!mine.equals(Buffer.from(c.ciphertext, 'base64url'))) throw new Error('build_fixture does not reproduce the uploader bytes of ' + c.name);
    n++;
  }
  if (n < 3) throw new Error('too few uploader cases checked');
}

/** One sealed app. Returns what the harness needs; the files go into [out]. */
const shared = new Map();
export const resetShared = () => shared.clear();
export function buildApp(out, name, { marker, config = {}, password, argon2 = FAST, clip, reuse, titleFor, extra, files: given, fallback = 'index.html', index = 'index.html' }) {
  const publicationKey = reuse ? Buffer.from(reuse.publicationKey, 'base64url') : rand(32);
  const publicationId = reuse ? reuse.publicationId : uuid();
  const driveId = reuse ? reuse.driveId : uuid();
  const appFolderId = reuse ? reuse.appFolderId : uuid();
  const owner = reuse ? reuse.owner : txid();
  const title = titleFor || 'Secret app';

  const paths = {};
  // `files` (given): a real app's files, as [{ path, plain, type, cipher, encoding?, stored? }], used instead of the fixture app.
  const files = given || [...appFiles({ marker, config, clip, extra }), ...uploaderFiles()];
  for (const f of files) {
    // One file is one transaction in every variant that has the same bytes.
    const sig = [f.path, f.cipher, f.encoding || '', f.tamper ? 't' : '', crypto.createHash('sha256').update(f.plain).digest('hex')].join('|');
    let made = shared.get(sig);
    if (!made) {
      const key = f.key || rand(32);
      const iv = f.iv || rand(12);
      const stored = f.ciphertext || (() => {
        const bytes = encryptFile(f.cipher, key, iv, f.stored || f.plain);
        if (f.tamper) bytes[3] ^= 1;
        return bytes;
      })();
      const id = txid();
      fs.writeFileSync(path.join(out, 'data', id), stored);
      made = { key, iv, id };
      shared.set(sig, made);
    }
    paths[f.path] = {
      dataTxId: made.id,
      size: f.plain.length,
      type: f.type,
      cipher: f.cipher,
      iv: b64u(made.iv),
      key: b64u(made.key),
      ...(f.encoding ? { encoding: f.encoding } : {}),
    };
  }
  const block = { v: 1, scope: { type: 'app', folderId: appFolderId }, index, ...(fallback ? { fallback } : {}), paths };
  const sealedIv = rand(12);
  const header = { publicationId, driveId, owner, scope: { type: 'app', folderId: appFolderId }, title };
  const sealedBytes = sealBlock(publicationKey, sealedIv, padSealedBlock(block), header);
  const sealedTx = txid();
  fs.writeFileSync(path.join(out, 'data', sealedTx), sealedBytes);
  const slots = [];
  if (password != null) {
    slots.push(passwordSlot({ password, salt: rand(16), iv: rand(12), ...argon2, publicationKey, publicationId }));
  }
  const publicationJson = buildPrivatePublicationJson({
    publicationId, driveId, appFolderId, owner, sealed: { txId: sealedTx, iv: b64u(sealedIv) }, slots, title,
    publishedAt: '2026-11-30T12:00:00.000Z',
    // The loader here is this branch's copy, not a release: a placeholder the rule asks for.
    viewer: { release: 'fixture', manifest: b64u(crypto.createHash('sha256').update('fixture loader').digest()) },
  });
  const dir = path.join(out, 'sites', name);
  fs.mkdirSync(dir, { recursive: true });
  fs.writeFileSync(path.join(dir, 'publication.json'), publicationJson);
  return {
    publicationKey: b64u(publicationKey), password, publicationId, driveId, appFolderId, owner, sealedTx,
    paths: Object.fromEntries(Object.entries(paths).map(([k, v]) => [k, { dataTxId: v.dataTxId, size: v.size, cipher: v.cipher, type: v.type }])),
  };
}

export function buildFixture(out, { clip } = {}) {
  selfCheck();
  fs.rmSync(out, { recursive: true, force: true });
  fs.mkdirSync(path.join(out, 'data'), { recursive: true });
  shared.clear();
  const keys = {};
  keys.basic = buildApp(out, 'basic', { marker: 'v1', password: 'correct horse battery staple', argon2: ARGON2_DEFAULTS, clip });
  // The same publication (key, id, password) with a new sealed block: a name moved to a new version.
  keys['basic-v3'] = buildApp(out, 'basic-v3', { marker: 'v3', password: 'correct horse battery staple', argon2: ARGON2_DEFAULTS, clip, reuse: keys.basic });
  // A different app: new key, new password.
  keys['basic-v2'] = buildApp(out, 'basic-v2', { marker: 'v2', password: 'a different password', clip });
  keys.cra = buildApp(out, 'cra', { marker: 'cra', config: { unregisterAll: true }, password: 'pw', clip });
  keys.pwa = buildApp(out, 'pwa', { marker: 'pwa', config: { ownSw: true }, password: 'pw', clip });
  // An app with no password: its link, or its key, is the only way in.
  keys.linkonly = buildApp(out, 'linkonly', { marker: 'lo', password: null, clip });
  // A password that is itself shaped like a key: it must never be sent as one while a slot exists.
  keys.keyshaped = buildApp(out, 'keyshaped', { marker: 'ks', password: b64u(rand(32)), clip });
  // publication.json with a changed title: the sealed block must not open (it is bound to the title).
  keys.tamper = buildApp(out, 'tamper', { marker: 'tamper', password: 'pw', clip });
  const tp = path.join(out, 'sites/tamper/publication.json');
  fs.writeFileSync(tp, fs.readFileSync(tp, 'utf8').replace('"title": "Secret app"', '"title": "Changed title"'));
  // A password slot outside the reader bounds is never run (the link key still opens it).
  keys['slot-bounds'] = buildApp(out, 'slot-bounds', { marker: 'bounds', password: 'pw', clip });
  const bp = path.join(out, 'sites/slot-bounds/publication.json');
  const bj = JSON.parse(fs.readFileSync(bp, 'utf8'));
  bj.slots[0].m = 4194304;
  fs.writeFileSync(bp, JSON.stringify(bj, null, 2));
  // Entries the loader refuses when it opens the block: the whole app does not open.
  keys['refuse-ctr-js'] = buildApp(out, 'refuse-ctr-js', { marker: 'r1', password: 'pw', clip, extra: [{ path: 'big.js', plain: crypto.randomBytes(2.5 * 1024 * 1024), type: 'application/x-javascript', cipher: 'AES256-CTR' }] });
  keys['refuse-type'] = buildApp(out, 'refuse-type', { marker: 'r2', password: 'pw', clip, extra: [{ path: 'odd.bin', plain: Buffer.from('x'), type: 'not a type', cipher: 'AES256-GCM' }] });
  // An encoding nobody knows changes how the bytes are decoded: the whole app is refused.
  keys['refuse-encoding'] = buildApp(out, 'refuse-encoding', { marker: 'r3', password: 'pw', clip, extra: [{ path: 'odd.mp4', plain: ramp(3000), type: 'video/mp4', cipher: 'AES256-GCM', encoding: 'br' }] });
  fs.writeFileSync(path.join(out, 'keys.json'), JSON.stringify(keys, null, 1));
  return keys;
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const out = path.resolve(process.argv[2] || path.join(os.tmpdir(), 'pa-fixture'));
  const ci = process.argv.indexOf('--clip');
  const keys = buildFixture(out, { clip: ci > 0 ? process.argv[ci + 1] : undefined });
  console.log('built', Object.keys(keys).join(', '), 'in', out, '| data files', fs.readdirSync(path.join(out, 'data')).length);
}
