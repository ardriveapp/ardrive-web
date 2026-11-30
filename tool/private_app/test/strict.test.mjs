// The tightened rules: strict gzip (one member, nothing after, CRC-32 and
// ISIZE), the 8 MiB cap, no CTR for pages or compressed files, request keys.
import assert from 'node:assert/strict';
import zlib from 'node:zlib';
import { test } from 'node:test';
import { core, rejectsWith } from './_load.mjs';

const text = new TextEncoder().encode('body { color: red }\n'.repeat(300));
const one = new Uint8Array(zlib.gzipSync(text, { level: 9 }));
const entry = { size: text.length, encoding: 'gzip' };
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
  await rejectsWith(core.unpackEntry({ size: 0, encoding: 'gzip' }, Uint8Array.of(0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 3)), 'encoding');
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
  return assert.rejects(core.unpackEntry({ encoding: 'gzip', size: core.MAX_GZIP_BYTES + 1 }, one), (e) => e.code === 'refused');
});

test('a page, script, style, WebAssembly or SVG must be GCM; CTR is refused', () => {
  for (const type of ['text/html', 'text/html; charset=utf-8', 'TEXT/HTML', 'text/css', 'text/javascript', 'application/javascript',
    'text/ecmascript', 'application/wasm', 'image/svg+xml', 'application/xhtml+xml', 'text/xml', 'application/xml']) {
    assert.ok(core.isExecutableType(type), type);
    assert.throws(() => core.refuseEntry({ cipher: 'AES256-CTR', type, size: 1 }), (e) => e.code === 'refused', type);
    core.refuseEntry({ cipher: 'AES256-GCM', type, size: 1 });
  }
  for (const type of ['image/png', 'video/mp4', 'audio/mpeg', 'application/json', 'application/octet-stream', 'font/woff2', 'application/pdf', 'text/plain', undefined, 5]) {
    assert.ok(!core.isExecutableType(type), String(type));
    core.refuseEntry({ cipher: 'AES256-CTR', type, size: 1 });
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

test('request key: cut at ? and #, decoded once, NFC, an isAppPath or nothing', () => {
  assert.equal(core.requestPath('/a/b.js?v=1'), 'a/b.js');
  assert.equal(core.requestPath('/a/b.js#top'), 'a/b.js');
  assert.equal(core.requestPath('/a/b.js?x=%3F#y'), 'a/b.js');
  assert.equal(core.requestPath('/?q=1'), '');
  assert.equal(core.requestPath('/docs/?q=1'), 'docs/');
  assert.equal(core.requestPath('/a%253Fb'), 'a%3Fb', 'decoded once: %25 gives %');
  assert.equal(core.requestPath('/a%3Fb'), null, 'a decoded ? is no path');
  assert.equal(core.requestPath('/a%23b'), null, 'a decoded # is no path');
  assert.equal(core.requestPath('/a%5Cb'), null, 'a decoded backslash');
  assert.equal(core.requestPath('/a%00b'), null, 'a control character');
  assert.equal(core.requestPath('/a%C2%85b'), null, 'a C1 control character');
  assert.equal(core.requestPath('/a//b'), null, 'an empty segment');
  assert.equal(core.requestPath('//'), null);
  assert.equal(core.requestPath('/a%2Fb.js'), 'a/b.js', 'an encoded slash is a slash, once');
  assert.equal(core.requestPath('/%2e%2e/x'), null);
  assert.equal(core.requestPath('/%ED%A0%80'), null, 'an encoded lone surrogate');
  assert.equal(core.requestPath('/%C3%28'), null, 'invalid UTF-8');
  assert.equal(core.requestPath('/' + 'a'.repeat(1025)), null, 'over 1,024 bytes');
});
