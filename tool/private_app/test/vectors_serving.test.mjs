// The serving sections of vectors-app.json (requests, gzip, serving,
// storedLengths, limits) through core.js, and the gzip framing against zlib.
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import vm from 'node:vm';
import fs from 'node:fs';
import zlib from 'node:zlib';
import { test } from 'node:test';
import { CORE_PATH, bytes, core, readJson } from './_load.mjs';

const v = readJson('test/publication/fixtures/sealed/vectors-app.json');

test('limits', () => {
  assert.equal(v.limits.maxPaths, core.MAX_APP_PATHS);
  assert.equal(v.limits.maxPathBytes, core.MAX_APP_PATH_BYTES);
  assert.equal(v.limits.maxGzipBytes, core.MAX_GZIP_BYTES);
  assert.equal(core.MAX_GZIP_BYTES, 8388608);
});

test('requests: every vector, with and without a fallback', () => {
  const r = v.requests;
  assert.ok(r.cases.length >= 42);
  const paths = Object.fromEntries(r.paths.map((k) => [k, {}]));
  const text = (x) => (x.kind === 'notfound' ? 'notfound' : `${x.kind}:${x.key}`);
  for (const c of r.cases) {
    assert.equal(text(core.resolveRequest({ index: r.index, fallback: r.fallback, paths }, c.request, { navigate: c.navigate })), c.expect, c.name);
    assert.equal(text(core.resolveRequest({ index: r.index, paths }, c.request, { navigate: c.navigate })), c.expectWithoutFallback, c.name);
  }
});

function gzipVectors() {
  assert.ok(v.gzip.length >= 15);
  return v.gzip;
}

test('gzip: every vector (one member decodes; framing, CRC, ISIZE, size and header faults are refused)', async () => {
  for (const g of gzipVectors()) {
    const entry = { cipher: 'AES256-GCM', encoding: 'gzip', size: g.size };
    if (g.error) {
      await assert.rejects(core.unpackEntry(entry, bytes(g.stored)), (e) => e instanceof core.CoreError && ['encoding', 'refused'].includes(e.code), g.name);
    } else {
      assert.deepEqual(await core.unpackEntry(entry, bytes(g.stored)), bytes(g.plaintext), g.name);
    }
  }
});

test('gzip: the same vectors with no DecompressionStream at all (the framing is core.js\'s own)', async () => {
  const self = { crypto: globalThis.crypto, TextEncoder, TextDecoder, atob, btoa };
  self.self = self;
  self.globalThis = self;
  const context = vm.createContext(self);
  vm.runInContext(fs.readFileSync(CORE_PATH, 'utf8'), context);
  const c = context.PrivateAppCore;
  assert.equal(typeof context.DecompressionStream, 'undefined');
  for (const g of gzipVectors()) {
    const entry = { cipher: 'AES256-GCM', encoding: 'gzip', size: g.size };
    const run = c.unpackEntry(entry, bytes(g.stored));
    if (g.error) await assert.rejects(run, g.name);
    else assert.equal(Buffer.from(await run).toString('base64url'), g.plaintext, g.name);
  }
});

test('gzip: bytes between the deflate end and the trailer, or after it, are refused', async () => {
  const data = Buffer.from('hello world, '.repeat(50));
  const gz = zlib.gzipSync(data, { level: 9 });
  const entry = { cipher: 'AES256-GCM', encoding: 'gzip', size: data.length };
  const u = (b) => Uint8Array.from(b);
  assert.deepEqual(await core.unpackEntry(entry, u(gz)), u(data));
  const body = gz.subarray(0, gz.length - 8);
  const trailer = gz.subarray(gz.length - 8);
  for (const gap of [Buffer.from([0]), Buffer.alloc(8), Buffer.from('xx')]) {
    await assert.rejects(core.unpackEntry(entry, u(Buffer.concat([body, gap, trailer]))), core.CoreError, `a gap of ${gap.length}`);
  }
  await assert.rejects(core.unpackEntry(entry, u(Buffer.concat([gz, Buffer.from([0])]))), core.CoreError, 'one after');
  await assert.rejects(core.unpackEntry({ ...entry, size: data.length * 2 }, u(Buffer.concat([gz, gz]))), core.CoreError, 'two members');
  await assert.rejects(core.unpackEntry(entry, u(gz.subarray(0, gz.length - 1))), core.CoreError, 'short trailer');
});

test('gzip: FHCRC is verified when the flag is set', async () => {
  const data = Buffer.from('x'.repeat(500));
  const raw = zlib.deflateRawSync(data);
  const tr = Buffer.alloc(8);
  tr.writeUInt32LE(zlib.crc32(data), 0);
  tr.writeUInt32LE(data.length, 4);
  const head = Buffer.from([0x1f, 0x8b, 8, 2, 0, 0, 0, 0, 0, 3]);
  const hcrc = Buffer.alloc(2);
  hcrc.writeUInt16LE(zlib.crc32(head) & 0xffff);
  const entry = { cipher: 'AES256-GCM', encoding: 'gzip', size: data.length };
  const good = Uint8Array.from(Buffer.concat([head, hcrc, raw, tr]));
  assert.deepEqual(await core.unpackEntry(entry, good), Uint8Array.from(data));
  const bad = good.slice();
  bad[10] ^= 1;
  await assert.rejects(core.unpackEntry(entry, bad), core.CoreError);
});

test('inflate agrees with zlib: levels, strategies, sizes, random and repetitive data', async () => {
  const samples = [Buffer.alloc(0), Buffer.from('a'), crypto.randomBytes(100000), Buffer.alloc(300000, 7),
    Buffer.from('the quick brown fox jumps over the lazy dog. '.repeat(5000)), crypto.randomBytes(70000)];
  const mixed = Buffer.concat([crypto.randomBytes(20000), Buffer.alloc(40000, 1), Buffer.from('abc'.repeat(10000))]);
  samples.push(mixed);
  for (const data of samples) {
    for (const level of [0, 1, 6, 9]) {
      for (const strategy of [zlib.constants.Z_DEFAULT_STRATEGY, zlib.constants.Z_FIXED, zlib.constants.Z_HUFFMAN_ONLY, zlib.constants.Z_RLE]) {
        const gz = zlib.gzipSync(data, { level, strategy });
        const out = await core.unpackEntry({ cipher: 'AES256-GCM', encoding: 'gzip', size: data.length }, Uint8Array.from(gz));
        assert.ok(Buffer.from(out).equals(data), `${data.length} level ${level} strategy ${strategy}`);
      }
    }
  }
});

test('serving: executable, and who may stream before the tag is checked', () => {
  assert.ok(v.serving.length >= 18);
  for (const s of v.serving) {
    assert.equal(core.isExecutableType(s.type), s.executable, s.type);
    assert.equal(core.mayStreamUnauthenticated({ cipher: 'AES256-GCM', type: s.type }), s.streamUnauthenticatedGcm, s.type);
    assert.equal(core.mayStreamUnauthenticated({ cipher: 'AES256-GCM', type: s.type, encoding: 'gzip' }), s.streamUnauthenticatedGcmGzip, s.type);
    assert.equal(core.mayStreamUnauthenticated({ cipher: 'AES256-CTR', type: s.type }), s.streamUnauthenticatedCtr, s.type);
  }
});

test('storedLengths: size is the plaintext length', () => {
  assert.ok(v.storedLengths.length >= 7);
  for (const s of v.storedLengths) {
    const entry = { cipher: s.cipher, size: s.size };
    if (s.ok) core.checkStoredLength(entry, s.storedLength);
    else assert.throws(() => core.checkStoredLength(entry, s.storedLength), core.CoreError, s.name);
  }
  core.checkStoredLength({ cipher: 'AES256-GCM', size: 5000, encoding: 'gzip' }, 300);
});

// Streams no compressor writes, built by hand, with a CRC32 and ISIZE that match what a lenient inflater would produce.
function member(deflate, plain) {
  const head = Buffer.from([0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 3]);
  const tr = Buffer.alloc(8);
  tr.writeUInt32LE(zlib.crc32(plain), 0);
  tr.writeUInt32LE(plain.length, 4);
  return Uint8Array.from(Buffer.concat([head, deflate, tr]));
}

test('inflate refuses a back-reference before the start, and a stored block with a bad NLEN', async () => {
  // Fixed block: length 3 (code 257), distance 1 (code 0), end of block, with nothing written yet.
  // Bits, LSB first: BFINAL 1, BTYPE 01, then 0000001 (257), 00000 (distance 1), 0000000 (256).
  const bitsOf = [1, 1, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
  const bytesOut = [];
  for (let i = 0; i < bitsOf.length; i += 8) bytesOut.push(bitsOf.slice(i, i + 8).reduce((a, b, k) => a | (b << k), 0));
  const entry = { cipher: 'AES256-GCM', encoding: 'gzip', size: 3 };
  await assert.rejects(core.unpackEntry(entry, member(Buffer.from(bytesOut), Buffer.alloc(3))), core.CoreError, 'distance too far back');

  // Stored block: final, LEN 3, NLEN not LEN's complement.
  const stored = Buffer.concat([Buffer.from([1, 3, 0, 0, 0]), Buffer.from('abc')]);
  await assert.rejects(core.unpackEntry(entry, member(stored, Buffer.from('abc'))), core.CoreError, 'bad NLEN');
  const ok = Buffer.concat([Buffer.from([1, 3, 0, 0xfc, 0xff]), Buffer.from('abc')]);
  assert.deepEqual(await core.unpackEntry(entry, member(ok, Buffer.from('abc'))), Uint8Array.from(Buffer.from('abc')));
});
