// The tightened rules: strict gzip (one member, nothing after, CRC-32 and
// ISIZE), the 8 MiB cap, no CTR for pages or compressed files, request keys.
import assert from 'node:assert/strict';
import zlib from 'node:zlib';
import { test } from 'node:test';
import { core, readJson, rejectsWith } from './_load.mjs';

const text = new TextEncoder().encode('body { color: red }\n'.repeat(300));
const one = new Uint8Array(zlib.gzipSync(text, { level: 9 }));
const entry = { size: text.length, encoding: 'gzip', cipher: 'AES256-GCM' };
const cat = (...parts) => Uint8Array.from(Buffer.concat(parts.map((p) => Buffer.from(p))));

test('strict gzip: one member decodes', async () => {
  assert.deepEqual(await core.unpackEntry(entry, one), text);
});

test('strict gzip: a second member, or anything after the first, is refused', async () => {
  await rejectsWith(core.unpackEntry(entry, cat(one, one)), 'encoding', 'two members');
  await rejectsWith(core.unpackEntry({ ...entry, size: text.length * 2 }, cat(one, one)), 'encoding', 'two members, size of both');
  await rejectsWith(core.unpackEntry(entry, cat(one, [0])), 'encoding', 'one zero byte after');
  await rejectsWith(core.unpackEntry(entry, cat(one, new Uint8Array(64))), 'encoding', 'zero padding after');
  await rejectsWith(core.unpackEntry(entry, cat(one, 'trailing junk, more than a trailer')), 'encoding', 'junk');
});

test('strict gzip: CRC-32 and ISIZE are checked', async () => {
  for (const [at, what] of [[one.length - 8, 'crc first byte'], [one.length - 5, 'crc last byte'], [one.length - 4, 'isize first'], [one.length - 1, 'isize last']]) {
    const bad = one.slice();
    bad[at] ^= 1;
    await rejectsWith(core.unpackEntry(entry, bad), 'encoding', what);
  }
});

test('strict gzip: a header of RFC 1952 with a name, a comment, extra and a header CRC decodes; reserved bits do not', async () => {
  const named = new Uint8Array(zlib.gzipSync(text, { level: 9 }));
  // Build a member with FEXTRA|FNAME|FCOMMENT by hand around the same deflate data.
  const raw = zlib.deflateRawSync(text, { level: 9 });
  const crc = Buffer.alloc(8);
  crc.writeUInt32LE(core.crc32(text), 0);
  crc.writeUInt32LE(text.length, 4);
  const header = Buffer.concat([Buffer.from([0x1f, 0x8b, 8, 4 | 8 | 16, 0, 0, 0, 0, 0, 3]), Buffer.from([3, 0, 1, 2, 3]),
    Buffer.from('a.css\0'), Buffer.from('a comment\0')]);
  const member = cat(header, raw, crc);
  assert.deepEqual(await core.unpackEntry(entry, member), text);
  assert.equal(named[0], 0x1f);
  const reserved = member.slice();
  reserved[3] |= 0x20;
  await rejectsWith(core.unpackEntry(entry, reserved), 'encoding', 'reserved flag');
  const method = member.slice();
  method[2] = 7;
  await rejectsWith(core.unpackEntry(entry, method), 'encoding', 'method not deflate');
});

test('strict gzip: too short to be a member', async () => {
  await rejectsWith(core.unpackEntry({ size: 0, encoding: 'gzip', cipher: 'AES256-GCM' }, Uint8Array.of(0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 3)), 'encoding');
  await rejectsWith(core.unpackEntry(entry, one.subarray(0, one.length - 9)), 'encoding', 'cut inside the data');
});

test('crc32 is the standard one', () => {
  assert.equal(core.crc32(new TextEncoder().encode('123456789')), 0xcbf43926);
  assert.equal(core.crc32(new Uint8Array(0)), 0);
});

test('a compressed file over 8 MiB is refused, at 8 MiB it is not', () => {
  assert.equal(core.MAX_GZIP_BYTES, 8 * 1024 * 1024);
  assert.throws(() => core.refuseEntry({ encoding: 'gzip', size: core.MAX_GZIP_BYTES + 1, cipher: 'AES256-GCM', type: 'text/css' }), (e) => e.code === 'refused');
  core.refuseEntry({ encoding: 'gzip', size: core.MAX_GZIP_BYTES, cipher: 'AES256-GCM', type: 'text/css' });
  // the cap is about gzip: a big plain file is fine
  core.refuseEntry({ size: core.MAX_GZIP_BYTES * 10, cipher: 'AES256-GCM', type: 'image/png' });
  core.refuseEntry({ encoding: 'br', size: core.MAX_GZIP_BYTES * 10, cipher: 'AES256-GCM', type: 'image/png' });
  return assert.rejects(core.unpackEntry({ encoding: 'gzip', size: core.MAX_GZIP_BYTES + 1, cipher: 'AES256-GCM' }, one), (e) => e.code === 'refused');
});

test('CTR is an allowlist: images, audio, video, fonts, a few data types; the rest must be GCM', () => {
  const allowed = ['image/png', 'image/jpeg', 'image/gif', 'image/webp', 'image/avif', 'image/bmp', 'audio/mpeg', 'audio/x-whatever', 'video/mp4',
    'Video/WebM; codecs=vp9', 'font/woff2', 'font/ttf', 'application/pdf', 'application/octet-stream', 'application/zip', 'application/json',
    'text/plain', 'TEXT/PLAIN; charset=utf-8', 'audio/x+xml'];  // the spec's list is by prefix: audio/* is audio/*
  for (const type of allowed) {
    assert.ok(core.ctrTypeAllowed(type), type);
    core.refuseEntry({ cipher: 'AES256-CTR', type, size: 1 });
  }
  const refused = ['text/html', 'text/html; charset=utf-8', 'TEXT/HTML', 'text/css', 'text/javascript', 'application/javascript', 'application/x-javascript',
    'text/ecmascript', 'application/wasm', 'image/svg+xml', 'application/xhtml+xml', 'text/xml', 'application/xml', 'application/rss+xml',
    'application/atom+xml', 'text/html,x', 'text/html x', 'text', '/', 'text/', '/html', 'a/b/c', 'text/plain,html', 'image/x-icon',
    'image/tiff', 'application/x-shockwave-flash', 'text/csv', 'text/markdown', '', ' ', undefined, null, 5, {}, 'text/ht\u0000ml'];
  for (const type of refused) {
    assert.ok(!core.ctrTypeAllowed(type), String(type));
    assert.throws(() => core.refuseEntry({ cipher: 'AES256-CTR', type, size: 1 }), (e) => e.code === 'refused', String(type));
    core.refuseEntry({ cipher: 'AES256-GCM', type, size: 1 });
  }
});

test('isExecutableType (the GCM-side classification the vectors pin)', () => {
  for (const type of ['text/html', 'text/html; charset=utf-8', 'TEXT/HTML', 'text/css', 'text/javascript', 'application/javascript', 'application/x-javascript',
    'application/wasm', 'image/svg+xml', 'application/xhtml+xml', 'text/xml', 'application/xml', 'application/rss+xml']) {
    assert.ok(core.isExecutableType(type), type);
  }
  for (const type of ['image/png', 'video/mp4', 'application/json', 'text/plain', 'font/woff2']) assert.ok(!core.isExecutableType(type), type);
});

test('readSealedBlock refuses, at open, a CTR page and a gzip over 8 MiB or in CTR', () => {
  const vec = readJson('test/publication/fixtures/sealed/vectors-app.json').pages[0];
  const config = JSON.parse(vec.publicationJson);
  const mk = (patch) => {
    const b = JSON.parse(vec.sealedPlaintext);
    b.paths['assets/logo.png'] = { ...b.paths['assets/logo.png'], ...patch };
    return b;
  };
  const bad = (patch) => assert.throws(() => core.readSealedBlock(mk(patch), config), (e) => e.code === 'invalid', JSON.stringify(patch));
  bad({ cipher: 'AES256-CTR', type: 'text/html' });
  bad({ cipher: 'AES256-CTR', type: 'application/x-javascript' });
  bad({ cipher: 'AES256-CTR', type: 'image/svg+xml' });
  bad({ cipher: 'AES256-CTR', type: 'nonsense' });
  bad({ cipher: 'AES256-CTR', encoding: 'gzip', type: 'image/png' });
  bad({ cipher: 'AES256-GCM', encoding: 'gzip', size: core.MAX_GZIP_BYTES + 1 });
  assert.ok(core.readSealedBlock(mk({ cipher: 'AES256-GCM', encoding: 'gzip', size: core.MAX_GZIP_BYTES }), config));
  assert.ok(core.readSealedBlock(mk({ cipher: 'AES256-CTR', type: 'image/png' }), config));
});

test('responseHeaders: the validated type, nosniff, and a download for what does not parse', () => {
  const h = (type) => core.responseHeaders({ type });
  assert.deepEqual(h('text/html'), { 'X-Content-Type-Options': 'nosniff', 'Content-Type': 'text/html; charset=utf-8' });
  assert.equal(h('TEXT/HTML; charset=iso-8859-1')['Content-Type'], 'text/html; charset=utf-8', 'parameters dropped');
  assert.equal(h('image/png')['Content-Type'], 'image/png');
  assert.equal(h('application/json')['Content-Type'], 'application/json');
  for (const bad of ['text/html,x', 'nonsense', '', 'text/html\r\nSet-Cookie: a=b', undefined, 5]) {
    assert.deepEqual(h(bad), { 'X-Content-Type-Options': 'nosniff', 'Content-Type': 'application/octet-stream', 'Content-Disposition': 'attachment' }, String(bad));
    assert.equal(core.responseHeaders({ type: bad })['X-Content-Type-Options'], 'nosniff');
  }
});

test('CTR with gzip is refused', () => {
  assert.throws(() => core.refuseEntry({ cipher: 'AES256-CTR', encoding: 'gzip', type: 'image/png', size: 5 }), (e) => e.code === 'refused');
  core.refuseEntry({ cipher: 'AES256-CTR', encoding: 'br', type: 'image/png', size: 5 });
});

test('only audio and video are served before the tag is checked', () => {
  for (const type of ['image/png', 'application/pdf', 'application/octet-stream', 'font/woff2']) {
    assert.equal(core.servePlan({ type, cipher: 'AES256-GCM', size: 90 * 1024 * 1024 }), 'whole', type);
  }
  for (const type of ['video/mp4', 'audio/ogg']) assert.equal(core.servePlan({ type, cipher: 'AES256-GCM', size: 90 * 1024 * 1024 }), 'stream', type);
});
