// node --test tool/publication/uploader_fixtures.test.mjs
//
// The bytes in test/publication/fixtures/uploader/uploader-bytes.json are
// written by the Dart uploader pipeline (packages/ardrive_crypto/test/
// uploader_byte_fixtures_test.dart). Node opens them here, with the layout
// docs/ArweaveFS.md gives for a private app's entries: a 12-byte IV, and the
// counter block iv || be32(n), n starting at 0 for AES256-CTR and at 2 for
// AES256-GCM (whose data is followed by the 16-byte tag). The phase 2 loader
// (web/private-app/core.js) is held to the same file.
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import zlib from 'node:zlib';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';

const FIXTURE = path.resolve(
  path.dirname(fileURLToPath(import.meta.url)),
  '../../test/publication/fixtures/uploader/uploader-bytes.json',
);
const file = JSON.parse(fs.readFileSync(FIXTURE, 'utf8'));
const b = (text) => Buffer.from(text, 'base64url');
const key = b(file.key);

const ramp = (n) => Buffer.from(Array.from({ length: n }, (_, i) => (i * 7 + (i >> 8)) & 255));

const counterBlock = (iv, n) => {
  const block = Buffer.alloc(16);
  iv.copy(block);
  block.writeUInt32BE(n, 12);
  return block;
};

/** The data of a case, as the uploader stored it, and the file as the app gets it. */
function inputs(c) {
  if (c.stored) return { stored: b(c.stored), plaintext: zlib.gunzipSync(b(c.stored)) };
  const plaintext = c.plaintext ? b(c.plaintext) : ramp(c.size);
  return { stored: plaintext, plaintext };
}

test('every Cipher-IV is 12 bytes, and the key 32', () => {
  assert.equal(key.length, 32);
  for (const c of file.cases) assert.equal(b(c.iv).length, 12, c.name);
});

test('the fixture opens from byte 0 with the documented layout', () => {
  assert.ok(file.cases.length >= 6);
  for (const c of file.cases) {
    const iv = b(c.iv);
    const ct = b(c.ciphertext);
    const { stored, plaintext } = inputs(c);
    assert.equal(c.size, plaintext.length, c.name);
    let opened;
    if (c.cipher === 'AES256-GCM') {
      // Standard AES-GCM with a 12-byte IV, tag last: Node's own mode, so
      // this also checks the tag.
      const d = crypto.createDecipheriv('aes-256-gcm', key, iv);
      d.setAuthTag(ct.subarray(ct.length - 16));
      opened = Buffer.concat([d.update(ct.subarray(0, ct.length - 16)), d.final()]);
      // The same bytes as counter mode from block 2 (the way a ranged read gets them).
      const ctr = crypto.createDecipheriv('aes-256-ctr', key, counterBlock(iv, 2));
      assert.deepEqual(Buffer.concat([ctr.update(ct.subarray(0, ct.length - 16)), ctr.final()]), stored, c.name);
    } else {
      assert.equal(c.cipher, 'AES256-CTR');
      const d = crypto.createDecipheriv('aes-256-ctr', key, counterBlock(iv, 0));
      opened = Buffer.concat([d.update(ct), d.final()]);
    }
    assert.deepEqual(opened, stored, c.name);
    if (c.encoding === 'gzip') {
      assert.equal(opened[0], 0x1f);
      assert.equal(opened[1], 0x8b);
      assert.ok(opened.length < plaintext.length, c.name);
    }
  }
});

test('a read from any block opens with iv || be32(n)', () => {
  for (const c of file.cases.filter((x) => x.size >= 5000)) {
    const iv = b(c.iv);
    const ct = b(c.ciphertext);
    const { stored } = inputs(c);
    const first = c.cipher === 'AES256-GCM' ? 2 : 0;
    for (const offset of [0, 1, 15, 16, 4093]) {
      const block = Math.floor(offset / 16);
      const from = block * 16;
      const to = Math.min(from + 64, stored.length);
      const d = crypto.createDecipheriv('aes-256-ctr', key, counterBlock(iv, first + block));
      const out = Buffer.concat([d.update(ct.subarray(from, to)), d.final()]);
      assert.deepEqual(out, stored.subarray(from, to), `${c.name} at ${offset}`);
    }
  }
});

test('the block number is the last four bytes, big-endian; the IV is the first twelve', () => {
  const c = file.cases.find((x) => x.cipher === 'AES256-CTR' && x.size < 10000);
  const iv = b(c.iv);
  assert.deepEqual(counterBlock(iv, 1).subarray(12), Buffer.from([0, 0, 0, 1]));
  assert.deepEqual(counterBlock(iv, 258).subarray(12), Buffer.from([0, 0, 1, 2]));
  // Any other placement of the IV does not open the data.
  const wrong = Buffer.alloc(16);
  iv.copy(wrong, 4);
  const d = crypto.createDecipheriv('aes-256-ctr', key, wrong);
  assert.notDeepEqual(Buffer.concat([d.update(b(c.ciphertext)), d.final()]), inputs(c).stored);
});

test('the chunk-boundary CTR case opens across the 256 KiB seam', () => {
  const c = file.cases.find((x) => x.name === 'ctr, past one 256 KiB chunk');
  const ct = b(c.ciphertext);
  const seam = 256 * 1024;
  const block = seam / 16;
  const d = crypto.createDecipheriv('aes-256-ctr', key, counterBlock(b(c.iv), block));
  const tail = Buffer.concat([d.update(ct.subarray(seam)), d.final()]);
  assert.deepEqual(tail, ramp(c.size).subarray(seam));
});
