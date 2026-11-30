// Ranges, the gzip rule, and how an entry is served.
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import zlib from 'node:zlib';
import { test } from 'node:test';
import { core, rejectsWith } from './_load.mjs';

const full = { kind: 'full' };
const unsat = { kind: 'unsatisfiable' };
const range = (start, end) => ({ kind: 'range', start, end });

test('parseRange', () => {
  const cases = [
    // [header, size, expected]
    [null, 100, full],
    [undefined, 100, full],
    ['', 100, full],
    ['bytes=0-0', 100, range(0, 0)],
    ['bytes=0-99', 100, range(0, 99)],
    ['bytes=10-19', 100, range(10, 19)],
    ['bytes=99-99', 100, range(99, 99)],
    // open-ended
    ['bytes=0-', 100, range(0, 99)],
    ['bytes=60-', 100, range(60, 99)],
    ['bytes=99-', 100, range(99, 99)],
    // the end is clamped to the last byte
    ['bytes=90-5000', 100, range(90, 99)],
    // suffix
    ['bytes=-1', 100, range(99, 99)],
    ['bytes=-10', 100, range(90, 99)],
    ['bytes=-100', 100, range(0, 99)],
    ['bytes=-5000', 100, range(0, 99)],
    // past the end: 416
    ['bytes=100-', 100, unsat],
    ['bytes=100-100', 100, unsat],
    ['bytes=5000-6000', 100, unsat],
    ['bytes=-0', 100, unsat],
    ['bytes=0-0', 0, unsat],
    ['bytes=0-', 0, unsat],
    ['bytes=-5', 0, unsat],
    // an empty body has no satisfiable range, but a missing header is fine
    [null, 0, full],
    // ignored: the whole body, as RFC 9110 allows
    ['bytes=5-2', 100, full],
    ['bytes=-', 100, full],
    ['bytes=0-1,5-6', 100, full],
    ['items=0-1', 100, full],
    ['bytes=a-b', 100, full],
    ['bytes= 0-1', 100, full],
    ['bytes=0-1x', 100, full],
    ['0-1', 100, full],
    ['bytes=--1', 100, full],
    ['bytes=-1-2', 100, full],
    // a number too big to be exact is still past the end, or clamped
    ['bytes=99999999999999999999-', 100, unsat],
    ['bytes=0-99999999999999999999', 100, range(0, 99)],
  ];
  for (const [header, size, expected] of cases) assert.deepEqual(core.parseRange(header, size), expected, `${header} of ${size}`);
});

// ---- the gzip rule ----------------------------------------------------

const text = new TextEncoder().encode('console.log("hello");\n'.repeat(200));
const gz = new Uint8Array(zlib.gzipSync(text, { level: 9 }));
const entry = (over) => ({ size: text.length, encoding: 'gzip', ...over });

test('gzip rule: the field and the magic agree: decode', async () => {
  assert.equal(gz[0], 0x1f);
  assert.equal(gz[1], 0x8b);
  assert.deepEqual(await core.unpackEntry(entry(), gz), text);
});

test('gzip rule: the field without the magic: an error, never the stored bytes', async () => {
  await rejectsWith(core.unpackEntry(entry({ size: text.length }), text), 'encoding');
  await rejectsWith(core.unpackEntry(entry({ size: 1 }), new Uint8Array([0x1f])), 'encoding', 'one byte');
  await rejectsWith(core.unpackEntry(entry({ size: 0 }), new Uint8Array(0)), 'encoding', 'no bytes');
  await rejectsWith(core.unpackEntry(entry({ size: 2 }), new Uint8Array([0x8b, 0x1f])), 'encoding', 'magic reversed');
});

test('gzip rule: the magic without the field: the bytes as they are', async () => {
  const e = entry({ encoding: undefined, size: gz.length });
  assert.deepEqual(await core.unpackEntry(e, gz), gz);
  const noKey = { size: gz.length };
  assert.deepEqual(await core.unpackEntry(noKey, gz), gz);
});

test('gzip rule: neither: the bytes as they are', async () => {
  assert.deepEqual(await core.unpackEntry({ size: text.length }, text), text);
});

test('gzip rule: an unknown encoding is ignored, with or without the magic', async () => {
  for (const encoding of ['br', 'deflate', 'GZIP', 'gzip ', '', 'identity']) {
    assert.deepEqual(await core.unpackEntry({ size: gz.length, encoding }, gz), gz, `"${encoding}" with magic`);
    assert.deepEqual(await core.unpackEntry({ size: text.length, encoding }, text), text, `"${encoding}" without`);
  }
});

test('gzip rule: the decoded length must be size', async () => {
  await assert.rejects(core.unpackEntry(entry({ size: text.length + 1 }), gz), /wrong length/, 'size too big');
  await assert.rejects(core.unpackEntry(entry({ size: text.length - 1 }), gz), /more than its size/, 'size too small');
  await rejectsWith(core.unpackEntry(entry({ size: 0 }), gz), 'encoding', 'size zero');
});

test('gzip rule: decoding stops at size + 1 bytes', async () => {
  const bomb = new Uint8Array(zlib.gzipSync(Buffer.alloc(256 * 1024 * 1024), { level: 9 }));
  assert.ok(bomb.length < 1024 * 1024);
  const t0 = Date.now();
  // Stopped at the bound, not unpacked whole and then found too long.
  await assert.rejects(core.unpackEntry({ size: 10, encoding: 'gzip' }, bomb), /more than its size/);
  assert.ok(Date.now() - t0 < 5000, 'stopped early');
});

test('gzip rule: a broken stream is an error', async () => {
  await rejectsWith(core.unpackEntry(entry(), gz.subarray(0, gz.length - 8)), 'encoding', 'truncated');
  const bad = gz.slice();
  bad[gz.length - 6] ^= 1; // the CRC
  await rejectsWith(core.unpackEntry(entry(), bad), 'encoding', 'bad crc');
  const junk = new Uint8Array([0x1f, 0x8b, ...crypto.randomBytes(64)]);
  await rejectsWith(core.unpackEntry(entry(), junk), 'encoding', 'junk');
});

test('an empty file compressed', async () => {
  const empty = new Uint8Array(zlib.gzipSync(Buffer.alloc(0)));
  assert.deepEqual(await core.unpackEntry({ size: 0, encoding: 'gzip' }, empty), new Uint8Array(0));
});

test('without gzip the bytes must be size long', async () => {
  await rejectsWith(core.unpackEntry({ size: 5 }, new Uint8Array(4)), 'encoding');
  await rejectsWith(core.unpackEntry({ size: 5 }, new Uint8Array(6)), 'encoding');
  assert.deepEqual(await core.unpackEntry({ size: 0 }, new Uint8Array(0)), new Uint8Array(0));
});

test('a range is cut from the decoded bytes', async () => {
  const body = await core.unpackEntry(entry(), gz);
  const r = core.parseRange('bytes=10-19', body.length);
  assert.deepEqual(body.subarray(r.start, r.end + 1), text.subarray(10, 20));
});

// ---- how an entry is served -------------------------------------------

test('servePlan: gzip is never streamed, whatever its type or size', () => {
  for (const type of ['video/mp4', 'audio/mpeg', 'image/svg+xml', 'application/octet-stream', 'text/css', 'image/png']) {
    for (const cipher of ['AES256-GCM', 'AES256-CTR']) {
      assert.equal(core.servePlan({ type, cipher, size: 500 * 1024 * 1024, encoding: 'gzip' }), 'whole', `${type} ${cipher}`);
    }
  }
});

test('servePlan: an unknown encoding does not change how a file is served', () => {
  assert.equal(core.servePlan({ type: 'video/mp4', cipher: 'AES256-CTR', size: 100, encoding: 'br' }), 'stream');
});

test('servePlan: pages and code are whole; media streams; a big CTR file streams', () => {
  const MiB = 1024 * 1024;
  const plan = (type, cipher, size) => core.servePlan({ type, cipher, size });
  assert.equal(plan('text/html', 'AES256-CTR', 200 * MiB), 'whole');
  assert.equal(plan('application/javascript', 'AES256-CTR', 20 * MiB), 'whole');
  assert.equal(plan('application/wasm', 'AES256-GCM', 20 * MiB), 'whole');
  assert.equal(plan('video/mp4', 'AES256-CTR', 1), 'stream');
  assert.equal(plan('audio/mpeg', 'AES256-GCM', 3 * MiB), 'stream');
  assert.equal(plan('video/mp4', 'AES256-CTR', 0), 'whole', 'nothing to stream');
  assert.equal(plan('image/png', 'AES256-CTR', 2 * MiB), 'whole');
  assert.equal(plan('image/png', 'AES256-CTR', 2 * MiB + 1), 'stream');
});

test('servePlan: GCM has a tag, so only media is served before it is checked', () => {
  const MiB = 1024 * 1024;
  assert.equal(core.servePlan({ type: 'application/pdf', cipher: 'AES256-GCM', size: 50 * MiB }), 'whole');
  assert.equal(core.servePlan({ type: 'image/png', cipher: 'AES256-GCM', size: 50 * MiB }), 'whole');
  assert.equal(core.servePlan({ type: 'video/mp4', cipher: 'AES256-GCM', size: 50 * MiB }), 'stream');
});
