// node --test "tool/private_app/test/*.test.mjs"
//
// The counters, against bytes written by the real ArDrive uploader pipeline
// (test/publication/fixtures/uploader/uploader-bytes.json). The spike's CTR
// assumed a 16-byte IV and a 128-bit counter; ArFS has a 12-byte IV and
// iv || be32(n). These tests are what catches that.
import assert from 'node:assert/strict';
import zlib from 'node:zlib';
import { test } from 'node:test';
import { bytes, core, ramp, readJson, rejectsWith } from './_load.mjs';

const fixture = readJson('test/publication/fixtures/uploader/uploader-bytes.json');

/** [entry] as the loader's entry would carry the case, [stored] what was encrypted, [plain] the file. */
function parts(c) {
  const stored = c.stored ? bytes(c.stored) : ramp(c.size);
  const plain = c.stored ? new Uint8Array(zlib.gunzipSync(stored)) : stored;
  const entry = { cipher: c.cipher, iv: c.iv, key: fixture.key, size: plain.length, ...(c.encoding ? { encoding: c.encoding } : {}) };
  const ct = bytes(c.ciphertext);
  // GCM's ciphertext ends with the 16-byte tag, which is not part of the data stream.
  const data = c.cipher === 'AES256-GCM' ? ct.subarray(0, ct.length - 16) : ct;
  return { entry, stored, plain, ct, data };
}

test('the counter block is the 12-byte IV, then the block number as a big-endian uint32', () => {
  const iv = Uint8Array.from({ length: 12 }, (_, i) => i + 1);
  assert.deepEqual([...core.counterBlock(iv, 0)], [...iv, 0, 0, 0, 0]);
  assert.deepEqual([...core.counterBlock(iv, 1)], [...iv, 0, 0, 0, 1]);
  assert.deepEqual([...core.counterBlock(iv, 258)], [...iv, 0, 0, 1, 2]);
  assert.deepEqual([...core.counterBlock(iv, 0xffffffff)], [...iv, 255, 255, 255, 255]);
  assert.throws(() => core.counterBlock(iv, 0x100000000), core.CoreError);
  assert.throws(() => core.counterBlock(iv, -1), core.CoreError);
  assert.throws(() => core.counterBlock(new Uint8Array(16), 0), core.CoreError, 'a 16-byte IV is not an ArFS IV');
});

test('every case of the real uploader opens whole', async () => {
  assert.ok(fixture.cases.length >= 6);
  for (const c of fixture.cases) {
    const { entry, stored, ct } = parts(c);
    assert.deepEqual(await core.decryptWhole(entry, ct), stored, c.name);
  }
});

test('a read at any offset opens: 0, 1, 15, 16, 4093 (both ciphers)', async () => {
  for (const c of fixture.cases.filter((x) => x.size >= 5000 || x.stored)) {
    const { entry, stored, data } = parts(c);
    for (const offset of [0, 1, 15, 16, 17, 4093, 4095, 4096]) {
      for (const length of [1, 2, 16, 33, 200]) {
        const end = Math.min(offset + length, stored.length);
        if (offset >= end) continue;
        const got = await core.decryptAt(entry, data.subarray(offset, end), offset);
        assert.deepEqual(got, stored.subarray(offset, end), `${c.name} at ${offset}+${length}`);
      }
      assert.deepEqual(await core.decryptAt(entry, data.subarray(offset), offset), stored.subarray(offset), `${c.name} from ${offset}`);
    }
  }
});

test('a read across the 256 KiB chunk seam opens', async () => {
  const c = fixture.cases.find((x) => x.name === 'ctr, past one 256 KiB chunk');
  const { entry, stored, data } = parts(c);
  const seam = 256 * 1024;
  for (const [from, to] of [[seam - 5, seam + 25], [seam - 16, seam + 16], [seam, seam + 100], [seam - 1, seam + 1], [seam - 7, stored.length]]) {
    assert.deepEqual(await core.decryptAt(entry, data.subarray(from, to), from), stored.subarray(from, to), `${from}..${to}`);
  }
  assert.deepEqual(await core.decryptWhole(entry, data), stored);
});

test('GCM data starts at block 2, CTR at block 0: the wrong start does not open', async () => {
  const gcm = parts(fixture.cases.find((x) => x.name === 'gcm, 5000 bytes'));
  const asCtr = await core.decryptAt({ ...gcm.entry, cipher: 'AES256-CTR' }, gcm.data, 0);
  assert.notDeepEqual(asCtr, gcm.stored, 'GCM read from block 0');
  const ctr = parts(fixture.cases.find((x) => x.name === 'ctr, 5000 bytes'));
  const asGcm = await core.decryptAt({ ...ctr.entry, cipher: 'AES256-GCM' }, ctr.data, 0);
  assert.notDeepEqual(asGcm, ctr.stored, 'CTR read from block 2');
});

test('a whole GCM file is not served unless its tag holds', async () => {
  const { entry, ct } = parts(fixture.cases.find((x) => x.name === 'gcm, 5000 bytes'));
  for (const at of [0, 2500, ct.length - 17, ct.length - 1]) {
    const bad = ct.slice();
    bad[at] ^= 1;
    await rejectsWith(core.decryptWhole(entry, bad), 'auth', `byte ${at}`);
  }
  await rejectsWith(core.decryptWhole(entry, ct.subarray(0, ct.length - 1)), 'auth', 'truncated');
  await rejectsWith(core.decryptWhole(entry, new Uint8Array(3)), 'auth', 'shorter than a tag');
  await rejectsWith(core.decryptWhole({ ...entry, key: 'A'.repeat(43) }, ct), 'auth', 'wrong key');
});

test('the empty file and a file under one block', async () => {
  for (const name of ['gcm, empty', 'gcm, 15 bytes (under one block)']) {
    const { entry, stored, ct } = parts(fixture.cases.find((x) => x.name === name));
    assert.deepEqual(await core.decryptWhole(entry, ct), stored, name);
  }
  assert.equal((await core.decryptAt({ cipher: 'AES256-CTR', iv: fixture.cases[0].iv, key: fixture.key }, new Uint8Array(0), 7)).length, 0);
});

test('decryptAt refuses what it cannot read', async () => {
  const { entry, data } = parts(fixture.cases[0]);
  await assert.rejects(core.decryptAt({ ...entry, cipher: 'AES256-CBC' }, data, 0), core.CoreError);
  await assert.rejects(core.decryptAt({ ...entry, iv: 'A'.repeat(22) }, data, 0), core.CoreError, 'an IV of 16 bytes');
  await assert.rejects(core.decryptAt(entry, data, -1), core.CoreError);
  await assert.rejects(core.decryptAt(entry, data, 1.5), core.CoreError);
});
