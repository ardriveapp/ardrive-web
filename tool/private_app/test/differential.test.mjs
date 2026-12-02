// seal.mjs (the reference) and core.js (the loader's copy) must agree on every
// vector and on generated input. The Dart codec is held to the same vectors by
// test/publication/sealed/*_vectors.dart; this file is the node half of the
// differential check.
import assert from 'node:assert/strict';
import zlib from 'node:zlib';
import { test } from 'node:test';
import * as ref from '../../publication/seal.mjs';
import { argon2Node, bytes, core, readJson } from './_load.mjs';

const phase1 = readJson('test/publication/fixtures/sealed/vectors.json');
const app = readJson('test/publication/fixtures/sealed/vectors-app.json');

// A seeded generator, so a failure repeats.
let seed = 0x9e3779b9;
const rand = (n) => {
  seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
  return seed % n;
};
const ALPHABET = ['a', 'b', '.', '..', '/', '//', '\\', '?', '#', '%', '%2e', '%2F', '\u0000', '\u0085', 'é', 'é', '\u{1f600}', '\ud800', '힤', 'ᆨ', ' ', 'index.html', '<', '&', ' '];
const word = () => Array.from({ length: rand(8) }, () => ALPHABET[rand(ALPHABET.length)]).join('');

const outcome = (fn) => {
  try {
    return { ok: fn() };
  } catch (e) {
    return { error: e.code ?? String(e) };
  }
};
const sameOutcome = (a, b, what) => {
  assert.deepEqual(a.error === undefined ? a : { error: 'x' }, b.error === undefined ? b : { error: 'x' }, what);
  assert.equal(a.error === undefined, b.error === undefined, what);
};

test('every phase 1 and app page: the same slots, AAD and block from both', async () => {
  for (const v of [...phase1.pages, ...phase1.readerPages, ...app.pages]) {
    const config = JSON.parse(v.publicationJson);
    assert.equal(ref.sealedAad(config), core.sealedAad(config), v.name);
    const a = ref.readPrivatePublication(config);
    const b = core.readPublication(config);
    assert.equal(a.passwordSlots.length, b.passwordSlots.length, v.name);
    assert.equal(a.ownerSlots.length, b.ownerSlots.length, v.name);
    for (const [x, y] of a.passwordSlots.map((s, i) => [s, b.passwordSlots[i]])) {
      assert.deepEqual([x.m, x.t, x.p, Buffer.from(x.salt).toString('hex')], [y.m, y.t, y.p, Buffer.from(y.salt).toString('hex')], v.name);
    }
    const opened = ref.openPage({ config, sealedBytes: bytes(v.sealed), linkKey: v.linkKey });
    const opened2 = await core.openPublication({ config, sealedBytes: bytes(v.sealed), linkKey: v.linkKey });
    assert.deepEqual(opened.block, opened2.block, v.name);
  }
});

test('every refusal: the same code from both, where core.js reads the block (the viewer reads a drive block)', async () => {
  for (const v of [...phase1.refusals, ...app.refusals]) {
    const config = JSON.parse(v.publicationJson);
    const given = { config, sealedBytes: bytes(v.sealed), linkKey: v.linkKey, input: v.input, driveKey: v.driveKey ? bytes(v.driveKey) : undefined };
    const coreGiven = { ...given, argon2: argon2Node };
    const a = outcome(() => ref.openPage(given));
    const b = await core.openPublication(coreGiven).then((ok) => ({ ok }), (e) => ({ error: e.code }));
    assert.equal(a.error, v.error, v.name);
    assert.equal(b.error, v.error, v.name);
  }
});

test('canonical JSON, duplicate keys, paths, types, requests: the same answer for generated input', () => {
  for (let i = 0; i < 3000; i++) {
    const key = word();
    assert.equal(ref.isAppPath(key), core.isAppPath(key), JSON.stringify(key));
    const type = [word(), `${word()}/${word()}`, `text/${word()}; charset=x`, 'image/png', 'application/json', 'text/plain'][rand(6)];
    assert.equal(ref.typeEssence(type), core.essenceOf(type), JSON.stringify(type));
    assert.equal(ref.isCtrType(type), core.ctrTypeAllowed(type), JSON.stringify(type));
    assert.equal(ref.isExecutableType(type), core.isExecutableType(type), JSON.stringify(type));
    const raw = `/${word()}${['', '?x', '#y', '/'][rand(4)]}`;
    for (const navigate of [true, false]) {
      const block = { index: 'index.html', fallback: 'index.html', paths: { 'index.html': {}, a: {}, 'é': {}, 'é': {} } };
      assert.deepEqual(ref.resolveRequest(block, raw, { navigate }), core.resolveRequest(block, raw, { navigate }), JSON.stringify(raw));
    }
    const value = { [word()]: { [word()]: [rand(9), word()] }, [word()]: word() };
    assert.equal(ref.canonicalJson(value), core.canonicalJson(value));
    // Two spellings of one key, or none.
    const k = JSON.stringify(word());
    const text = [`{${k}:1,${k}:2}`, `{${k}:{${k}:1},"z":[{${k}:1,${k}:1}]}`, `{${k}:1,"b":{${k}:2}}`, `[{${k}:1},{${k}:1}]`][rand(4)];
    assert.equal(ref.findDuplicateKey(text), core.findDuplicateKey(text), text);
  }
});

test('gzip, with and without a header CRC: both decoders accept and refuse the same streams', async () => {
  const data = Buffer.from('differential gzip data, '.repeat(20));
  const members = [];
  for (const flags of [0, 2, 8, 10, 16, 18, 24, 26, 4, 6]) {
    const head = Buffer.from([0x1f, 0x8b, 8, flags, 0, 0, 0, 0, 0, 255]);
    let header = Buffer.alloc(0);
    if (flags & 4) header = Buffer.concat([header, Buffer.from([3, 0, 1, 2, 3])]);
    if (flags & 8) header = Buffer.concat([header, Buffer.from('n\0')]);
    if (flags & 16) header = Buffer.concat([header, Buffer.from('c\0')]);
    const crc16 = Buffer.alloc(2);
    for (const flip of [0, 1]) {
      const hc = flags & 2 ? Buffer.from(crc16) : Buffer.alloc(0);
      if (flags & 2) hc.writeUInt16LE((zlib.crc32(Buffer.concat([head, header])) & 0xffff) ^ flip);
      const trailer = Buffer.alloc(8);
      trailer.writeUInt32LE(zlib.crc32(data));
      trailer.writeUInt32LE(data.length, 4);
      members.push(Buffer.concat([head, header, hc, zlib.deflateRawSync(data), trailer]));
    }
  }
  for (let i = 0; i < 400; i++) {
    const m = Buffer.from(members[rand(members.length)]);
    for (let j = rand(3); j > 0; j--) m[rand(m.length)] ^= 1 << rand(8);
    const size = [data.length, data.length + 1, 0][rand(3)];
    const a = outcome(() => Buffer.from(ref.decodeStoredGzip(m, { size })).toString('hex'));
    const b = await core.unpackEntry({ cipher: 'AES256-GCM', encoding: 'gzip', size }, Uint8Array.from(m)).then((ok) => ({ ok: Buffer.from(ok).toString('hex') }), (e) => ({ error: e.code }));
    assert.equal(a.error === undefined, b.error === undefined, `${m.toString('hex')} size ${size}`);
    if (a.ok) assert.equal(a.ok, b.ok);
  }
});
